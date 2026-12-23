"""Hinoki: float instructions of 32-bit games without standing still (Dynarmic's ARM64 backend).

The sticky flags of float instructions (FPSR) were set to zero before the first float instruction of a block and read
back before every access to memory and at the end of the block. Both make the processor wait until everything before
them is done: loops with floats and memory took many times as long as the same code by itself. The processor collects
these flags anyway. Now they are set to zero when the game's code is entered, and added to what the game has when it
is left or asks for them. The Switch core has run Mario Kart 8 this way since 23 December (.ci/eden/adapt.py).

For the 3DS core apply.py calls this. For PS Vita vita3k/ios/patches/0011-dynarmic-quick-floats.patch is its result.
"""
import sys
from pathlib import Path


def apply(dynarmic):
    arm = Path(dynarmic) / "src/dynarmic/backend/arm64"

    def edit(name, before, after):
        path = arm / name
        text = path.read_text()
        assert text.count(before) == 1, (name, before[:60], text.count(before))
        path.write_text(text.replace(before, after))

    if "Overwrite();\n" in (arm / "fpsr_manager.h").read_text():
        return
    edit("fpsr_manager.cpp", """    if (!fpsr_loaded)
        return;

    code.LDR(Wscratch0, Xstate, state_fpsr_offset);
    code.MRS(Xscratch1, oaknut::SystemReg::FPSR);
    code.ORR(Wscratch0, Wscratch0, Wscratch1);
    code.STR(Wscratch0, Xstate, state_fpsr_offset);

    fpsr_loaded = false;
""", "    // Hinoki: the processor keeps them until the game's code is left\n")
    edit("fpsr_manager.cpp", """    if (fpsr_loaded)
        return;

    code.MSR(oaknut::SystemReg::FPSR, XZR);

    fpsr_loaded = true;
""", "")
    edit("fpsr_manager.cpp", """    if (fpsr_loaded) {
        code.MRS(Xscratch1, oaknut::SystemReg::FPSR);
        code.ORR(dest, dest, Wscratch1);
    }
}
""", """    code.MRS(Xscratch1, oaknut::SystemReg::FPSR);
    code.ORR(dest, dest, Wscratch1);
}

void FpsrManager::Overwrite() {
    code.MSR(oaknut::SystemReg::FPSR, XZR);
}
""")
    edit("fpsr_manager.h", "    void Overwrite() { fpsr_loaded = false; }\n", "    void Overwrite();\n")
    edit("fpsr_manager.h", "    bool fpsr_loaded = false;\n", "")
    edit("emit_arm64_a32.cpp", """    code.ORR(Wscratch0, Wscratch0, Wscratch1);
    code.ORR(Wfpscr, Wfpscr, Wscratch0);
""", """    code.ORR(Wscratch0, Wscratch0, Wscratch1);
    code.ORR(Wfpscr, Wfpscr, Wscratch0);
    code.MRS(Xscratch0, oaknut::SystemReg::FPSR);
    code.ORR(Wfpscr, Wfpscr, Wscratch0);
""")
    for bits in ("32", "64"):
        name = f"a{bits}_address_space.cpp"
        text = (arm / name).read_text()
        enter = "        code.MSR(oaknut::SystemReg::FPCR, Xscratch0);\n\n        code.LDAR(Wscratch0, Xhalt);\n"
        step = "        code.MSR(oaknut::SystemReg::FPCR, Xscratch0);\n\n        oaknut::Label step_hr_loop;\n"
        for start in (enter, step):
            edit(name, start, start.replace("Xscratch0);\n", "Xscratch0);\n        code.MSR(oaknut::SystemReg::FPSR, XZR);\n", 1))
        leave = "        code.LDR(Wscratch0, SP, offsetof(StackLayout, save_host_fpcr));\n"
        edit(name, leave, f"""        code.LDR(Wscratch0, Xstate, offsetof(A{bits}JitState, fpsr));
        code.MRS(Xscratch1, oaknut::SystemReg::FPSR);
        code.ORR(Wscratch0, Wscratch0, Wscratch1);
        code.STR(Wscratch0, Xstate, offsetof(A{bits}JitState, fpsr));

""" + leave)
        # Making new code uses floats itself: what they leave behind is not the game's
        ways = ["        code.LDR(X0, l_this);\n        code.MOV(X1, Xstate);\n        code.MOV(X2, SP);\n        code.LDR(Xscratch0, l_addr);\n        code.BLR(Xscratch0);\n",
                "        code.LDR(X0, l_this);\n        code.MOV(X1, Xstate);\n        code.LDR(Xscratch0, l_addr);\n        code.BLR(Xscratch0);\n"]
        way = next(w for w in ways if text.count(w) == 1)
        edit(name, way, f"""        code.LDR(W0, Xstate, offsetof(A{bits}JitState, fpsr));
        code.MRS(X1, oaknut::SystemReg::FPSR);
        code.ORR(W0, W0, W1);
        code.STR(W0, Xstate, offsetof(A{bits}JitState, fpsr));
{way}        code.MSR(oaknut::SystemReg::FPSR, XZR);
""")
    # A check of the recompiler itself, after each instruction it makes
    edit("emit_arm64.cpp", "        reg_alloc.AssertAllUnlocked();\n", "")


if __name__ == "__main__":
    apply(sys.argv[1])
