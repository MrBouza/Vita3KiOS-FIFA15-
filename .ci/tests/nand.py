"""Run from repository root with python3 .ci/tests/nand.py. No console data required."""
from pathlib import Path
from tempfile import TemporaryDirectory
import subprocess,zipfile
with TemporaryDirectory() as d:
 d=Path(d)
 source=d/'nand.cpp'
 source.write_text(r'''#include "nand_import.h"
#include <iostream>
int main(int argc, char** argv) {
    try {
        nand_import::Prepare prepare;
        if (argc == 4) prepare = [&](const auto& file, bool compressed, uint64_t tid) -> std::string {
            if (tid != 0x0004003000008f02ULL) return "Unexpected ID";
            if (compressed) return {};
            if (file.string().find(".nand-import-") == std::string::npos) return "Outside staging";
            // Stand in for the frontend with a separate known prepared fixture.
            std::filesystem::copy_file(argv[3], file, std::filesystem::copy_options::overwrite_existing);
            return {};
        };
        auto r = nand_import::install(argv[1], argv[2], prepare);
        size_t candidates = 0;
        for (const auto& [_, files] : r.homes) candidates += files.size();
        std::cout << r.added << " " << r.skipped << " " << candidates << "\n";
    } catch (const std::exception& e) {
        std::cout << e.what() << "\n";
        return 1;
    }
}
''')
 subprocess.run(['cc','-c','external/miniz/miniz.c','-o',d/'miniz.o'],check=True)
 subprocess.run(['c++','-std=c++20','-Iexternal/miniz','-Ivita3k/ios/n3ds',source,d/'miniz.o','-o',d/'nand'],check=True)
 u=d/'user'
 z=Path(d)/'nand.zip'
 def test(entries,expected,*fixtures):
  with zipfile.ZipFile(z,'w',zipfile.ZIP_DEFLATED) as out:
   for n,b in entries.items():out.writestr(n,b)
  t=subprocess.run([d/'nand',z,u,*fixtures],capture_output=True,text=True)
  print(t.stdout.strip())
  assert (t.returncode!=0 if expected is None else t.stdout.strip()==expected and t.returncode==0)
  assert not list(u.glob('.nand-import-*'))
  return t.stdout
 h=bytearray(65536)
 h[256:260]=b'NCCH';h[0x18f]=4;h[0x118:0x120]=int('0004003000008f02',16).to_bytes(8,'little')
 game='title/00040030/00008f02/content/00000001.app'
 a='nand/'+'0'*32+'/'
 p=u/a/game
 test({a+game:h,a+'data/personal.bin':b'XX'},'1 0 1')
 assert p.read_bytes()==h and not (u/a/'data').exists()
 h[-1]=4
 test({game:h},'0 1 1')
 assert p.read_bytes()[-1]==0
 test({a+game.replace('8f','98'):h},None)
 test({'../escaped':h},None)
 test({game:h,game.upper():h},None)
 test({'nand.bin':h},None)
 h[0x18f]=0
 assert 'keys' in test({game:h},None)
 assert p.read_bytes()[-1]==0
 h[0x18f]=4
 p.unlink()
 save=p.parent.parent/'data'/'save.bin'
 save.parent.mkdir()
 save.write_bytes(b'preserve')
 other='title/00040010/00001234/content/00000000.app'
 wrapper='My 3DS backup/CTRNAND/'
 test({(wrapper+game).upper().replace('/','\\'):h,wrapper+other:b'', '__MACOSX/'+game:h},'1 0 1')
 assert save.read_bytes()==b'preserve' and p.read_bytes()==h
 test({'one/'+game:h,'two/'+other:h},None)
 p.unlink()
 test({game[6:]:h},'1 0 1')
 p.unlink()
 test({game:h,'/tmp/evil':h},None)
 fixture=d/'prepared.app'
 fixture.write_bytes(h)
 encrypted=bytearray(h)
 encrypted[0x18f]=0
 test({game:encrypted},'1 0 1',fixture)
 assert p.read_bytes()==h and zipfile.ZipFile(z).read(game)==encrypted
 p.unlink()
 test({game:h,game.replace('01.app','02.app'):h},'1 0 2')
 p.unlink()
 (p.parent/'00000002.app').unlink()
 test({game:b'Z3DS'+bytes(1024)},'1 0 1',fixture)
 p.unlink()
 assert 'Incomplete' in test({game:b''},None)
 assert 'Unrecognized' in test({game:bytes(1024)},None)
 test({game:h,game.replace('01.app','02.app'):b''},None)
 assert not p.exists()
 p.parent.rmdir()
 p.parent.symlink_to(Path(d))
 test({game:h,other:h},None)
 assert not (u/a/other).exists() and save.read_bytes()==b'preserve'
