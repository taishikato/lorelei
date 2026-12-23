# A wake word does not work on the current recognizer

Tested on 2026-07-17 and 2026-07-18 with the built-in microphone of a MacBook Pro.
The question was whether Lorelei could listen for its own name instead of a shortcut.

`DictationTranscriber` detected the name in 0 of 15 tries, at the desk and across the room.
It hears 'Lorelei' alone as common words, such as 'roll red eye'.
It takes no key terms, so it cannot be told to expect the name.
A list of those words would match normal speech all the time.

Cost was not the problem.
Processor use was about 1 to 3 percent while the probe listened, with short peaks up to 20 percent.
No false detection happened in about 10 quiet minutes, which is too short to prove much.
One session also stopped giving results after about 45 idle minutes, and the cause is unknown.

## Options for another try

1. `SFSpeechRecognizer` with `contextualStrings`, which can expect a name.
2. A wake phrase made of common words, where false detections become the hard part.
3. A small model made for keyword detection, which adds a dependency and training data.

The probe is still in debug builds ([debug a build](../runbooks/debug-a-build.md)).
