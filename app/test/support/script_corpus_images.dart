/// The frozen corpus, addressed by case name (see `support/frozen_corpus.dart` for the loader and
/// `test/fixtures/corpus/README.md` for the schema).
///
/// The readable view's tests name the case they reconstruct - `loop_yield`, `call_two_args` - so
/// they compare against expected text for a specific program rather than "whatever is in the
/// directory". The frozen copy is the app's contract, so a re-sync that renames or drops a case
/// fails these tests loudly instead of silently testing less.
library;

import 'frozen_corpus.dart';

/// The image of the frozen case called [name].
///
/// Throws [StateError] when the frozen corpus carries no such case: a test that names a case is
/// asserting it exists, and an absent one is a broken fixture rather than a skip.
List<int> frozenCorpusImage(String name) {
  for (final one in loadFrozenCorpus()) {
    if (one.name == name) return one.image;
  }
  throw StateError(
    'the frozen corpus carries no case called $name - re-sync test/fixtures/corpus/',
  );
}

/// The names of every frozen case, so a suite can check its own list against the fixture.
List<String> frozenCorpusNames() => [
  for (final one in loadFrozenCorpus()) one.name,
];
