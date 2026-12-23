#!/bin/bash
# Makes shaders that are all different, and times how they are compiled (see shaders.cpp). In a folder with libMoltenVK.dylib
set -e; here="$(cd "$(dirname "$0")" && pwd)"; count="${1:-48}"; rm -rf spv; mkdir spv
python3 - "$count" <<'P'
import random, sys
for k in range(6 * int(sys.argv[1])):
    r = random.Random(k + 1000); body = ""
    for j in range(60):
        a, b, c = (r.randrange(8) for _ in range(3)); f = r.choice(["sin(v[%d]) * %f + v[%d]", "v[%d] * %f - v[%d].yzwx", "mix(v[%d], vec4(%f), v[%d])", "fract(v[%d] * %f) + sqrt(abs(v[%d]))"])
        body += "    v[%d] = %s;\n" % (c, f % (a, r.uniform(0.1, 3), b))
        if j % 12 == 5: body += "    for (int i = 0; i < %d; i++) { v[%d] += v[%d] * %f; if (v[%d].x > %f) break; }\n" % (r.randrange(3, 9), a, b, r.uniform(0.1, 1), c, r.uniform(5, 9))
    open("spv/%d.comp" % k, "w").write("#version 450\nlayout(local_size_x = 8) in;\nlayout(binding = 0) buffer B { vec4 d[]; };\nvoid main() {\n    vec4 v[8]; for (int i = 0; i < 8; i++) v[i] = d[gl_GlobalInvocationID.x * 8 + i];\n" + body + "    for (int i = 0; i < 8; i++) d[gl_GlobalInvocationID.x * 8 + i] = v[i];\n}\n")
P
for f in spv/*.comp; do glslang -V --target-env vulkan1.1 -o "${f%.comp}.spv" "$f" >/dev/null; done
xcrun clang++ -std=c++20 -O1 -I"${VULKAN_HEADERS:-/opt/homebrew/include}" "$here/shaders.cpp" -o shaders
./shaders "$count"
