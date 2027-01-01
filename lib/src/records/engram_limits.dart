// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// An engram's size limits, fixed when it is made, the same on every member
/// (records-and-files.md, decision 1).
final class EngramLimits {
  /// A [noteLimit] in bytes of UTF-8, from [leastNoteLimit] to
  /// [mostNoteLimit], and a [fileCap] in bytes.
  EngramLimits({required this.noteLimit, required this.fileCap}) {
    if (noteLimit < leastNoteLimit || noteLimit > mostNoteLimit) {
      throw ArgumentError.value(
        noteLimit,
        'noteLimit',
        'must be from $leastNoteLimit to $mostNoteLimit',
      );
    }
    if (fileCap < 0) {
      throw ArgumentError.value(fileCap, 'fileCap', 'must not be negative');
    }
  }

  /// The smallest note limit any engram may set: 64 bytes, for now (N131).
  ///
  /// A change has about 80 bytes of overhead however short it is, so under a
  /// note limit of about 24 a full note can't be sealed. 64 is a margin above
  /// that: a full note brought in as one insert takes about 1,380 of the
  /// 1,536 bytes allowed.
  static const leastNoteLimit = 64;

  /// The largest note limit any engram may set: 128 KiB, the size of a
  /// note's Markdown text in UTF-8, as BrainFrame stores it on disk.
  ///
  /// The number comes from memory, not storage. A note open as a `crdt_lf`
  /// document costs about 550 bytes of memory for each character, and the
  /// smallest device, a Raspberry Pi Zero 2 W with 512 MB, leaves the whole
  /// app about 448 MB. BrainFrame caps notes at 128 KiB so that one fits
  /// (`docs/design/note-size-ceiling.md` in brainframe), and an engram can't
  /// raise it, or a note one member wrote could be too big for another to
  /// open. Measurements since suggest a note at the full limit may still not
  /// fit, depending on its history (N125).
  ///
  /// This limits notes only. Files placed in an engram, such as PDFs or
  /// images, are never held whole, and have their own cap, [fileCap].
  static const mostNoteLimit = 128 * 1024;

  /// How many bytes a record's body may take for each byte of note: a
  /// `crdt_lf` change takes about 22 for each character, and a character
  /// takes at least one byte.
  static const bodyBytesPerNoteByte = 24;

  /// The room a record's header has: the largest is about 7.4 KB.
  static const headerRoom = 8 * 1024;

  /// The largest record any engram allows: about 3 MiB.
  static const mostRecordCap =
      mostNoteLimit * bodyBytesPerNoteByte + headerRoom;

  /// The largest note's Markdown text, in bytes of UTF-8. Not files: see
  /// [fileCap].
  final int noteLimit;

  /// The largest file placed in the engram, in bytes: a PDF, an image or
  /// anything else that isn't a note.
  final int fileCap;

  /// The most a record's sealed body may take, its tag included.
  int get bodyCap => noteLimit * bodyBytesPerNoteByte;

  /// The most a whole record may take: its header and its sealed body.
  int get recordCap => bodyCap + headerRoom;
}
