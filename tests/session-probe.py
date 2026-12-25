# platform: macOS-only -- Mac OS X 10.9's Python 2.7.5 and Security.framework, in the guest
# session-probe.py: exit 0 when this process's security session has graphic access, else 1.
#
# spec: tests/aqua.bats -- java.awt.GraphicsEnvironment.isHeadless() asks this same question
#       (SessionGetInfo, sessionHasGraphicAccess), and launchctl managername does not answer it: it
#       said Aqua for a command still in ssh's session. The guest has no JDK, so this asks directly.
import ctypes
import sys

security = ctypes.CDLL("/System/Library/Frameworks/Security.framework/Security")
session = ctypes.c_uint32()
attributes = ctypes.c_uint32()
# callerSecuritySession is -1, sessionHasGraphicAccess 0x10 (Security/AuthSession.h)
status = security.SessionGetInfo(
    ctypes.c_uint32(0xFFFFFFFF), ctypes.byref(session), ctypes.byref(attributes)
)
graphic = status == 0 and bool(attributes.value & 0x10)
print(
    "session %d, attributes 0x%x, graphic access: %s"
    % (session.value, attributes.value, "yes" if graphic else "no")
)
sys.exit(0 if graphic else 1)
