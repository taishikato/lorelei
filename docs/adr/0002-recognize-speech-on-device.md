# Recognize speech on the device only

Accepted 2026-07-02.

Lorelei transcribes with Apple's SpeechAnalyzer and `DictationTranscriber`, which run on the Mac.
`SPEC.md` 1.2 records the current behavior.

## Considered options

- OpenAI's cloud transcription, which an earlier version used.
  It sends audio off the Mac and needs an API key, while Lorelei otherwise needs only a ChatGPT sign-in.
- `SFSpeechRecognizer`, which an earlier version also had.
  SpeechAnalyzer is the newer API, and one provider is simpler to keep than two.

## Consequences

- Lorelei needs macOS 26 or later.
- `DictationTranscriber` accepts no key terms, which rules out a wake word on this path ([investigation](../investigations/wake-word.md)).
- `BuddyTranscriptionProvider` stays as the protocol between Lorelei and the recognizer, so another provider can replace this one.
