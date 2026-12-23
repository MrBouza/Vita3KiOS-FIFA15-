"""The crashed thread of a macOS crash report (.ips), and what the others were doing."""
import json, sys
text = open(sys.argv[1]).read()
report = json.loads(text[text.index("\n"):])
images = report["usedImages"]
print(report.get("exception"), report.get("termination"))
for number, thread in enumerate(report["threads"]):
    crashed = thread.get("triggered")
    print("thread", number, thread.get("name", ""), "CRASHED" if crashed else "")
    for frame in thread["frames"][: 25 if crashed else 5]:
        print("   ", images[frame["imageIndex"]].get("name"), frame.get("symbol", hex(frame["imageOffset"]))[:110])
