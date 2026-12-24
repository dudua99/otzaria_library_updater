import 'dart:io';
import 'dart:math';

import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// כמו DB של הפצה: הנתונים נכנסים קודם והאינדקס נבנה אחריהם (דפים צפופים),
/// ואז "patch": הכנסות אקראיות לאמצע האינדקס ומחיקות.
void _buildSwollen(String path, {int rows = 60000, int patchRows = 20000}) {
  final db = sqlite3.open(path);
  try {
    db.execute('PRAGMA page_size = 4096');
    db.execute('PRAGMA journal_mode = DELETE');
    db.execute(
      'CREATE TABLE link (id INTEGER PRIMARY KEY, target INTEGER NOT NULL, '
      'source INTEGER NOT NULL, note TEXT)',
    );
    db.execute('CREATE TABLE side (id INTEGER PRIMARY KEY, blob TEXT)');
    final rnd = Random(7);
    db.execute('BEGIN');
    final ins = db.prepare('INSERT INTO link VALUES (?, ?, ?, ?)');
    for (var i = 1; i <= rows; i++) {
      ins.execute([i * 2, rnd.nextInt(1 << 30), rnd.nextInt(1 << 30), 'n$i']);
    }
    ins.close();
    db.execute(
      "INSERT INTO side SELECT id, printf('%.500c', 'x') FROM link "
      'WHERE id <= 4000',
    );
    db.execute('COMMIT');
    db.execute('CREATE INDEX idx_link_target ON link(target)');
    db.execute('CREATE INDEX idx_link_source ON link(source, target)');

    // ה-"patch": הכנסות לאמצע (id אי-זוגי), מחיקות, וטבלה שנמחקת ונבנית.
    db.execute('BEGIN');
    final up = db.prepare('INSERT OR IGNORE INTO link VALUES (?, ?, ?, ?)');
    for (var i = 0; i < patchRows; i++) {
      up.execute([
        rnd.nextInt(rows) * 2 + 1,
        rnd.nextInt(1 << 30),
        rnd.nextInt(1 << 30),
        'p$i',
      ]);
    }
    up.close();
    db.execute('DELETE FROM link WHERE id % 7 = 0');
    db.execute('DROP TABLE side');
    db.execute('CREATE TABLE side (id INTEGER PRIMARY KEY, blob TEXT)');
    db.execute('COMMIT');
  } on SqliteException {
    rethrow;
  } finally {
    db.close();
  }
}

List<List<Object?>> _dump(String path) {
  final db = sqlite3.open(path, mode: OpenMode.readOnly);
  try {
    return [
      for (final r in db.select('SELECT * FROM link ORDER BY id')) r.values,
      for (final r in db.select(
        "SELECT type, name, tbl_name, sql FROM sqlite_schema ORDER BY name",
      ))
        r.values,
      for (final r in db.select(
        'SELECT target, id FROM link INDEXED BY idx_link_target '
        'ORDER BY target, id',
      ))
        r.values,
    ];
  } finally {
    db.close();
  }
}

String _integrity(String path) {
  final db = sqlite3.open(path, mode: OpenMode.readOnly);
  try {
    return db.select('PRAGMA integrity_check').single.values.single as String;
  } finally {
    db.close();
  }
}

void main() {
  late Directory tmp;
  late String dbPath;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('library_db_compactor');
    dbPath = '${tmp.path}/seforim.db';
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  int? plenty(String _) => 1 << 40;

  test('a swollen DB is replaced by a tight copy with the same content', () {
    _buildSwollen(dbPath);
    final before = _dump(dbPath);
    final sizeBefore = File(dbPath).lengthSync();

    final result = LibraryDbCompactor(
      freeBytesFor: plenty,
      minWasteBytes: 1,
    ).compactIfNeeded(dbPath);

    expect(result.compacted, isTrue, reason: '$result');
    expect(result.bytesBefore, sizeBefore);
    expect(result.bytesAfter, File(dbPath).lengthSync());
    // לפחות רבע מהבזבוז שנמדד חזר לדיסק.
    expect(sizeBefore - result.bytesAfter, greaterThan(result.wasteBytes ~/ 4));
    expect(result.bytesAfter, lessThan(sizeBefore * 0.9));
    expect(_dump(dbPath), before);
    expect(_integrity(dbPath), 'ok');
    expect(File(LibraryDbCompactor.tempPathFor(dbPath)).existsSync(), isFalse);

    // אחרי הדחיסה אין מה לדחוס שוב.
    final again = LibraryDbCompactor(
      freeBytesFor: plenty,
      minWasteBytes: 1,
    ).compactIfNeeded(dbPath);
    expect(again.compacted, isFalse);
    expect(again.skippedReason, 'below baseline');
    expect(
      File(LibraryDbCompactor.baselinePathFor(dbPath)).readAsStringSync(),
      '${result.bytesAfter}',
    );
  });

  void buildTight(String path) {
    final db = sqlite3.open(path);
    db.execute('PRAGMA page_size = 4096');
    db.execute('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)');
    db.execute(
      'WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM c '
      'WHERE i < 50000) INSERT INTO t SELECT i, (i * 7919) % 100003 FROM c',
    );
    db.execute('CREATE INDEX idx_t_v ON t(v)');
    db.close();
  }

  void writeBaseline(int bytes) => File(
    LibraryDbCompactor.baselinePathFor(dbPath),
  ).writeAsStringSync('$bytes');

  int readBaseline() => int.parse(
    File(LibraryDbCompactor.baselinePathFor(dbPath)).readAsStringSync(),
  );

  test('the baseline skips the measurement until the file grows past it', () {
    buildTight(dbPath);
    final size = File(dbPath).lengthSync();
    final compactor = LibraryDbCompactor(
      freeBytesFor: plenty,
      minWasteBytes: 1,
    );
    // לא גדל מעל ה-baseline ואין דפים פנויים: לא מודדים ולא דוחסים.
    writeBaseline(size - 1);
    expect(compactor.isWasteful(dbPath), isFalse);
    final skipped = compactor.compactIfNeeded(dbPath);
    expect(skipped.skippedReason, 'below baseline');
    expect(readBaseline(), size - 1, reason: 'not measured, not rewritten');

    // גדל ב-6% ויותר מעליו: מודדים; הקובץ צפוף, אז ה-baseline מתעדכן.
    writeBaseline(size ~/ 2);
    expect(compactor.isWasteful(dbPath), isFalse);
    expect(readBaseline(), greaterThan(size ~/ 2));
    expect(readBaseline(), lessThanOrEqualTo(size));

    // baseline פגום = אין baseline: מודדים.
    writeBaseline(0);
    File(LibraryDbCompactor.baselinePathFor(dbPath)).writeAsStringSync('x');
    expect(compactor.isWasteful(dbPath), isFalse);
    expect(readBaseline(), lessThanOrEqualTo(size));
  });

  test('free pages pass the baseline even when the file did not grow', () {
    // patch שמוחק תוכן (v42→v43 האמיתי): בזבוז בלי גידול של הקובץ.
    _buildSwollen(dbPath);
    final size = File(dbPath).lengthSync();
    writeBaseline(size);
    final compactor = LibraryDbCompactor(
      freeBytesFor: plenty,
      minWasteBytes: 1,
    );
    expect(compactor.isWasteful(dbPath), isTrue);
    final result = compactor.compactIfNeeded(dbPath);
    expect(result.compacted, isTrue, reason: '$result');
    expect(readBaseline(), result.bytesAfter);
  });

  test('a tight DB (index built after the data) is left alone', () {
    final db = sqlite3.open(dbPath);
    db.execute('PRAGMA page_size = 4096');
    db.execute('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)');
    db.execute(
      'WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM c '
      'WHERE i < 50000) INSERT INTO t SELECT i, (i * 7919) % 100003 FROM c',
    );
    db.execute('CREATE INDEX idx_t_v ON t(v)');
    db.close();
    final size = File(dbPath).lengthSync();
    final modified = File(dbPath).lastModifiedSync();

    final result = LibraryDbCompactor(
      freeBytesFor: plenty,
      minWasteBytes: 1,
    ).compactIfNeeded(dbPath);

    expect(result.compacted, isFalse);
    expect(result.skippedReason, 'below threshold');
    expect(result.wasteBytes, lessThan(size * 0.06));
    expect(
      LibraryDbCompactor(
        freeBytesFor: plenty,
        minWasteBytes: 1,
      ).isWasteful(dbPath),
      isFalse,
    );
    expect(File(dbPath).lengthSync(), size);
    expect(File(dbPath).lastModifiedSync(), modified);
  });

  test('not enough free space: nothing is written', () {
    _buildSwollen(dbPath);
    final bytes = File(dbPath).readAsBytesSync();

    final result = LibraryDbCompactor(
      freeBytesFor: (_) => 1 << 20,
      minWasteBytes: 1,
    ).compactIfNeeded(dbPath);

    expect(result.compacted, isFalse);
    expect(result.skippedReason, startsWith('not enough free space'));
    expect(File(dbPath).readAsBytesSync(), bytes);
    expect(File(LibraryDbCompactor.tempPathFor(dbPath)).existsSync(), isFalse);
  });

  test('unknown free space counts as not enough', () {
    _buildSwollen(dbPath);
    final result = LibraryDbCompactor(
      freeBytesFor: (_) => null,
      minWasteBytes: 1,
    ).compactIfNeeded(dbPath);
    expect(result.compacted, isFalse);
    expect(result.skippedReason, startsWith('not enough free space'));
  });

  test('a non-empty rollback journal or WAL file blocks the replace', () {
    _buildSwollen(dbPath);
    final bytes = File(dbPath).readAsBytesSync();
    for (final side in ['-journal', '-wal']) {
      final f = File('$dbPath$side')..writeAsStringSync('x');
      final result = LibraryDbCompactor(
        freeBytesFor: plenty,
        minWasteBytes: 1,
      ).compactIfNeeded(dbPath);
      expect(result.compacted, isFalse);
      expect(result.skippedReason, 'side file $side is not empty');
      f.deleteSync();
    }
    expect(File(dbPath).readAsBytesSync(), bytes);
  });

  test('a DB in WAL mode is never replaced', () {
    _buildSwollen(dbPath);
    final db = sqlite3.open(dbPath);
    db.execute('PRAGMA journal_mode = WAL');
    db.close();
    final result = LibraryDbCompactor(
      freeBytesFor: plenty,
      minWasteBytes: 1,
    ).compactIfNeeded(dbPath);
    expect(result.compacted, isFalse);
    expect(result.skippedReason, 'journal_mode wal');
  });

  test('a temp copy left by a cut run is removed and the DB stays usable', () {
    _buildSwollen(dbPath);
    final before = _dump(dbPath);
    // קטיעה באמצע VACUUM INTO: נשאר קובץ זמני חלקי, המקור לא נגע.
    File(LibraryDbCompactor.tempPathFor(dbPath)).writeAsStringSync('partial');

    final result = LibraryDbCompactor(
      freeBytesFor: plenty,
      minWasteBytes: 1,
    ).compactIfNeeded(dbPath);

    expect(result.compacted, isTrue);
    expect(_dump(dbPath), before);
    expect(_integrity(dbPath), 'ok');
    expect(File(LibraryDbCompactor.tempPathFor(dbPath)).existsSync(), isFalse);
  });

  test('measureWasteBytes counts free pages and empty index space', () {
    _buildSwollen(dbPath);
    final db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    final pageSize = db.select('PRAGMA page_size').single.values.single as int;
    final free = db.select('PRAGMA freelist_count').single.values.single as int;
    db.close();
    final waste = const LibraryDbCompactor().measureWasteBytes(dbPath);
    expect(free, greaterThan(0));
    expect(waste, greaterThan(free * pageSize));
  });
}
