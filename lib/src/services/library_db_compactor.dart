import 'dart:io';

import 'package:sqlite3/sqlite3.dart' as sqlite3;

import 'disk_space_probe.dart';

/// מה נמדד ומה נעשה בקריאה אחת ל-[LibraryDbCompactor.compactIfNeeded].
class LibraryDbCompactResult {
  /// גודל הקובץ לפני.
  final int bytesBefore;

  /// גודל הקובץ אחרי (שווה ל-[bytesBefore] כשלא נדחס).
  final int bytesAfter;

  /// הבזבוז שנמדד: דפים פנויים + בתים ריקים בדפי האינדקסים.
  final int wasteBytes;

  /// true כשהקובץ הוחלף בעותק דחוס.
  final bool compacted;

  /// למה לא נדחס (null כשנדחס).
  final String? skippedReason;

  const LibraryDbCompactResult({
    required this.bytesBefore,
    required this.bytesAfter,
    required this.wasteBytes,
    required this.compacted,
    this.skippedReason,
  });

  @override
  String toString() =>
      'LibraryDbCompactResult(before: $bytesBefore, after: $bytesAfter, '
      'waste: $wasteBytes, compacted: $compacted, skipped: $skippedReason)';
}

/// מחזיר ל-`seforim.db` את הגודל של קובץ טרי מאותה גרסה.
///
/// למה: ה-DB של ההפצה בנוי באינדקסים צפופים (100% בכל דף). כל patch שבועי
/// מכניס שורות לאמצע האינדקסים, וכל הכנסה לדף מלא מפצלת אותו לשניים חצי
/// ריקים; מחיקות משאירות חורים, ו-migrations שמוחקות ובונות טבלה משאירות דפים
/// פנויים. SQLite אינו מקטין קובץ לבד. נמדד על ההפצות האמיתיות: v40 טרי +
/// ארבעה patches = 4,848 MB, מול 4,442 MB של v44 טרי (+407 MB).
///
/// איך: `VACUUM INTO` לקובץ זמני באותה תיקייה, fsync, ואז החלפה אטומית
/// (rename). התוכן הלוגי זהה בהגדרה (אותן שורות, אותם rowid-ים), ולכן ה-hash
/// הלוגי וה-patch הבא אינם מושפעים. ה-DB המקורי אינו נכתב כלל: קטיעה בכל
/// שלב משאירה אותו שלם, ולכל היותר קובץ זמני שנמחק בקריאה הבאה.
///
/// מתי: רק כשהבזבוז עולה על [minWasteFraction] מהקובץ וגם על
/// [minWasteBytes], ורק כשיש מקום פנוי לעותק נוסף. הקורא אחראי לקרוא לזה
/// כשאין חיבורים אחרים לקובץ מצד האפליקציה (למשל מיד אחרי `apply`, לפני
/// פתיחת ה-DB מחדש); תוכנה אחרת שמחזיקה את הקובץ פתוח ב-Windows מכשילה את
/// ההחלפה, ואז הקובץ הזמני נמחק והמקור נשאר כמו שהוא.
class LibraryDbCompactor {
  /// סף יחסי: חלק הבזבוז מגודל הקובץ שמעליו דוחסים.
  final double minWasteFraction;

  /// סף מוחלט בבתים; מונע דחיסה של קבצים קטנים בגלל אחוזים.
  final int minWasteBytes;

  /// מרווח המקום הפנוי שנדרש מעבר לגודל העותק החדש.
  final int freeSpaceMarginBytes;

  /// מדידת המקום הפנוי; ניתן להחלפה בבדיקות.
  final int? Function(String path) freeBytesFor;

  const LibraryDbCompactor({
    this.minWasteFraction = 0.06,
    this.minWasteBytes = 64 << 20,
    this.freeSpaceMarginBytes = 256 << 20,
    this.freeBytesFor = DiskSpaceProbe.freeBytesFor,
  });

  /// נתיב הקובץ הזמני של [dbPath].
  static String tempPathFor(String dbPath) => '$dbPath.compact-tmp';

  /// קובץ צד עם הגודל הצפוף המשוער של [dbPath] (בתים, טקסט). בזכותו המדידה
  /// היקרה (קריאת דפי האינדקסים) רצה רק כשהגידול מעליו ועוד הדפים הפנויים
  /// (PRAGMA זול) מגיעים לסף; בלעדיו (ריצה ראשונה) מודדים פעם אחת. הדפים
  /// הפנויים נספרים כי patch שמוחק תוכן משאיר בזבוז בלי שהקובץ גדל
  /// (v42→v43 האמיתי: ‎-200 MB תוכן, 239 MB דפים פנויים).
  static String baselinePathFor(String dbPath) => '$dbPath.compact-baseline';

  /// דפים פנויים + בתים ריקים בדפי האינדקסים (קריאה בלבד: קורא את דפי
  /// האינדקסים, כשליש מהקובץ, ולא את הטבלאות).
  int measureWasteBytes(String dbPath) {
    final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
    try {
      return _wasteBytes(db);
    } finally {
      db.close();
    }
  }

  static int _wasteBytes(sqlite3.Database db) {
    final pageSize = db.select('PRAGMA page_size').single.values.single as int;
    final free = db.select('PRAGMA freelist_count').single.values.single as int;
    final unused =
        db
                .select(
                  "SELECT coalesce(sum(unused), 0) AS u FROM dbstat "
                  "WHERE name IN (SELECT name FROM sqlite_schema "
                  "WHERE type = 'index')",
                )
                .single['u']
            as int;
    return free * pageSize + unused;
  }

  /// האם [compactIfNeeded] ידחוס (בלי לבדוק מקום פנוי וקבצי צד). זול כשהקובץ
  /// לא גדל מעל קובץ ה-baseline; אחרת מודד ב-[measureWasteBytes]. מיועד לקורא
  /// שצריך לסגור את חיבוריו לפני הדחיסה, כדי לא לסגור אותם לחינם.
  bool isWasteful(String dbPath) {
    final size = File(dbPath).lengthSync();
    if (_belowBaseline(dbPath, size)) return false;
    final waste = measureWasteBytes(dbPath);
    if (waste < minWasteBytes || waste < size * minWasteFraction) {
      _writeBaseline(dbPath, size - waste);
      return false;
    }
    return true;
  }

  /// מודד, ואם יש בזבוז מעל הסף ומקום פנוי — דוחס ומחליף את [dbPath].
  LibraryDbCompactResult compactIfNeeded(String dbPath) {
    final tmp = tempPathFor(dbPath);
    _deleteIfExists(tmp);
    final before = File(dbPath).lengthSync();

    LibraryDbCompactResult skipped(int waste, String why) =>
        LibraryDbCompactResult(
          bytesBefore: before,
          bytesAfter: before,
          wasteBytes: waste,
          compacted: false,
          skippedReason: why,
        );

    // יומן פתוח = טרנזקציה שלא הסתיימה או WAL שלא נוקה: אסור להחליף קובץ
    // שקבצי הצד שלו שייכים אליו.
    for (final side in ['-journal', '-wal']) {
      final f = File('$dbPath$side');
      if (f.existsSync() && f.lengthSync() > 0) {
        return skipped(0, 'side file $side is not empty');
      }
    }

    if (_belowBaseline(dbPath, before)) return skipped(0, 'below baseline');

    final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
    int waste;
    try {
      final mode =
          db.select('PRAGMA journal_mode').single.values.single as String;
      if (mode.toLowerCase() == 'wal') return skipped(0, 'journal_mode wal');
      waste = _wasteBytes(db);
      if (waste < minWasteBytes || waste < before * minWasteFraction) {
        _writeBaseline(dbPath, before - waste);
        return skipped(waste, 'below threshold');
      }
      final free = freeBytesFor(dbPath);
      final need = before - waste + freeSpaceMarginBytes;
      if (free == null || free < need) {
        return skipped(waste, 'not enough free space ($free < $need)');
      }
      db.execute('VACUUM INTO ?', [tmp]);
    } catch (_) {
      _deleteIfExists(tmp);
      rethrow;
    } finally {
      db.close();
    }

    try {
      // VACUUM INTO אינו מסנכרן את הקובץ החדש; בלי fsync, נפילת חשמל אחרי
      // ה-rename עלולה להשאיר קובץ חלקי בשם האמיתי.
      final raf = File(tmp).openSync(mode: FileMode.append);
      try {
        raf.flushSync();
      } finally {
        raf.closeSync();
      }
      File(tmp).renameSync(dbPath);
    } on FileSystemException catch (e) {
      // למשל Windows: תוכנה אחרת מחזיקה את הקובץ פתוח. המקור לא נגע.
      _deleteIfExists(tmp);
      return skipped(waste, 'replace failed: ${e.message}');
    }
    final after = File(dbPath).lengthSync();
    _writeBaseline(dbPath, after);
    return LibraryDbCompactResult(
      bytesBefore: before,
      bytesAfter: after,
      wasteBytes: waste,
      compacted: true,
    );
  }

  /// true כשה-baseline מראה שאין טעם למדוד: הגידול מעליו ועוד הדפים הפנויים
  /// מתחת לסף.
  bool _belowBaseline(String dbPath, int size) {
    final baseline = _readBaseline(dbPath);
    if (baseline == null) return false;
    final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
    final int freeBytes;
    try {
      final pageSize =
          db.select('PRAGMA page_size').single.values.single as int;
      freeBytes =
          pageSize *
          (db.select('PRAGMA freelist_count').single.values.single as int);
    } finally {
      db.close();
    }
    final grown = size > baseline ? size - baseline : 0;
    final bound = grown + freeBytes;
    return bound < minWasteBytes || bound < size * minWasteFraction;
  }

  static int? _readBaseline(String dbPath) {
    try {
      final v = int.tryParse(
        File(baselinePathFor(dbPath)).readAsStringSync().trim(),
      );
      return v != null && v > 0 ? v : null;
    } catch (_) {
      return null;
    }
  }

  static void _writeBaseline(String dbPath, int bytes) {
    try {
      File(baselinePathFor(dbPath)).writeAsStringSync('$bytes');
    } catch (_) {
      // רק אופטימיזציה: בלי הקובץ מודדים שוב בפעם הבאה.
    }
  }

  static void _deleteIfExists(String path) {
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }
}
