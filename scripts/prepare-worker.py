"""Build compatibility updates in disposable copies of verified Go dependencies."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys


out = Path(sys.argv[1]).resolve()
kakao = Path.cwd().name == "KakaoTalk"
module = "github.com/frrad/mooo" if kakao else "go.mau.fi/mautrix-bluesky"
info = json.loads(subprocess.check_output(["go", "mod", "download", "-json", module]))
if not info.get("Dir") or not info.get("Sum"):
    raise SystemExit("Dependency unavailable")
lock = Path("go.sum").read_text()
if f"{module} {info['Version']} {info['Sum']}" not in lock.splitlines():
    raise SystemExit("Unknown module version")
dest = out / "dependency"
shutil.copytree(info["Dir"], dest)
if kakao:
    source = dest / "internal/privatejson/privatejson.go"
    data = source.read_text()
    def patch(*edits):
        global data
        for before, after in edits:
            if data.count(before) != (2 if before.startswith("if err := f.Sync") else 1):
                raise SystemExit("Unexpected device state implementation")
            data = data.replace(before, after, 1)
    patch(
    ('"encoding/json"','''"encoding/json"
    "crypto/aes"
    "crypto/cipher"
    "bytes"'''),
    ('const MaxSize = 2 << 20','''const MaxSize = 2 << 20
var deviceKey cipher.AEAD
func BindKey(input io.Reader) error {
    b:=make([]byte,32)
    if _,err:=io.ReadFull(input,b);err!=nil{return err}
    key,err:=aes.NewCipher(b)
    if err!=nil{return err}
    deviceKey,err=cipher.NewGCMWithRandomNonce(key)
    return err
}
const scope="ohm.KakaoTalk.device.v1"'''),
    ('decoder := json.NewDecoder(io.LimitReader(f, MaxSize))','''raw,err:=io.ReadAll(io.LimitReader(f,MaxSize+65))
    if err!=nil || deviceKey==nil || len(raw)>MaxSize+64{return zero,false,ErrCorrupt}
    decoded,err:=deviceKey.Open(nil,nil,raw,[]byte(scope))
    if err!=nil{return zero,false,ErrCorrupt}
    decoder := json.NewDecoder(bytes.NewReader(decoded))'''),
    ('encoder := json.NewEncoder(f)','''var buf bytes.Buffer
    encoder := json.NewEncoder(&buf)'''),
    ('if err := f.Sync(); err != nil {','''if deviceKey==nil || buf.Len()>MaxSize{return ErrCorrupt}
    if _,err:=f.Write(deviceKey.Seal(nil,nil,buf.Bytes(),[]byte(scope)));err!=nil{return ErrCorrupt}
    if err := f.Sync(); err != nil {'''))
else:
    source = dest / "pkg/connector/login.go"
    data = source.read_text().replace('import (', 'import (\n "go.mau.fi/util/l10n"', 1)
    data = re.sub(r'(?m)^(\s*(?:Name|Description|Instructions):\s*)(".*"|fmt\.Sprintf\(.*\)),',
                  r'\1l10n.Unlocalized(\2),', data)
source.chmod(0o600)
source.write_text(data)
# Go resolves local module paths relative to the original module directory.
relative = os.path.relpath(dest)
(out / "worker.mod").write_text(Path("go.mod").read_text() + f'\nreplace {module} => "{relative}"\n')
shutil.copyfile("go.sum", out / "worker.sum")
