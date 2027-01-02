import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/database/note_content_hash.dart';
import 'package:scripta/features/sync/webdav/webdav_mapping.dart';

void main() {
  group('computeNoteContentFingerprint', () {
    test('vettori noti: vuoto e "abc"', () {
      expect(
        computeNoteContentFingerprint(''),
        const NoteContentFingerprint(
          hash: 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
          bytes: 0,
        ),
      );
      expect(
        computeNoteContentFingerprint('abc'),
        const NoteContentFingerprint(
          hash: 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
          bytes: 3,
        ),
      );
    });

    test('byte UTF-8, non caratteri: accenti ed emoji', () {
      // 'é' = 2 byte, '😀' = 4 byte.
      expect(computeNoteContentFingerprint('é').bytes, 2);
      expect(computeNoteContentFingerprint('a😀b').bytes, 6);
    });

    test('coerente con webdav_mapping esistente', () {
      for (final content in ['', 'nota', '# Titolo\n\nTesto é 😀']) {
        final fingerprint = computeNoteContentFingerprint(content);
        final legacy = noteContentHashAndSize(content);
        expect(fingerprint.hash, legacy.hash);
        expect(fingerprint.hash, noteContentHash(content));
        expect(fingerprint.bytes, legacy.size);
        expect(fingerprint.isValid, isTrue);
      }
    });
  });

  group('isValidNoteFingerprint', () {
    final valid = computeNoteContentFingerprint('abc');

    test('accetta una coppia ben formata', () {
      expect(isValidNoteFingerprint(valid.hash, valid.bytes), isTrue);
      expect(isValidNoteFingerprint(valid.hash, 0), isTrue);
    });

    test('rifiuta null, malformati e byte negativi (in dubbio)', () {
      expect(isValidNoteFingerprint(null, 3), isFalse);
      expect(isValidNoteFingerprint(valid.hash, null), isFalse);
      expect(isValidNoteFingerprint(valid.hash, -1), isFalse);
      expect(isValidNoteFingerprint('', 0), isFalse);
      expect(isValidNoteFingerprint(valid.hash.toUpperCase(), 3), isFalse);
      expect(isValidNoteFingerprint(valid.hash.substring(1), 3), isFalse);
      expect(isValidNoteFingerprint('${valid.hash}0', 3), isFalse);
      expect(isValidNoteFingerprint('g' * 64, 3), isFalse);
    });
  });

  test('costanti del contratto', () {
    expect(noteContentHashColumn, 'content_hash');
    expect(noteContentBytesColumn, 'content_bytes');
    expect(noteHashCheckpointKey, 'notehash:v1:checkpoint');
    expect(noteHashCompletedAtKey, 'notehash:v1:completed_at');
  });
}
