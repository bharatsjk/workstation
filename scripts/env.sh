# Sourced by the other scripts. Flags that let Swift Testing work with the command line tools alone.
cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." || exit 1
FW=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
TESTFLAGS=()
if [ -d "$FW/Testing.framework" ]; then
  TESTFLAGS=(-Xswiftc -F -Xswiftc "$FW" -Xlinker -F -Xlinker "$FW" -Xlinker -rpath -Xlinker "$FW" -Xlinker -rpath -Xlinker "$FW/../usr/lib")
fi
JOBS="${JOBS:-4}"
