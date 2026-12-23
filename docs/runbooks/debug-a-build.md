# Debug a build without speaking

Debug builds accept `lorelei://` URLs and write a log.
Release builds have neither.

| Goal | Command |
| --- | --- |
| Run a command as if it was spoken | `open -g 'lorelei://run?prompt=Open%20TextEdit'` |
| Log what accessibility can read in the frontmost app | `open -g 'lorelei://ax-probe'` |
| Do the same after turning on an Electron app's accessibility tree | `open -g 'lorelei://ax-probe?wake=1'` |
| Start or stop the wake word probe | `open -g 'lorelei://wake-probe?on=1'`, `on=0` |

Pass `-g` every time.
Without it, `open` brings Lorelei to the front, and the probe then reads Lorelei instead of the app you meant.

Follow the log with:

```bash
tail -f /tmp/lorelei-diag.txt
```

The log holds app names, character counts, roles, status codes and error messages.
It never holds what the user said, selected or typed.
Keep it that way when you add a line.
