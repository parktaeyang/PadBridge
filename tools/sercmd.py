#!/usr/bin/env python3
"""동글에 시리얼 명령을 보내고 응답을 출력한다. 사용: sercmd.py <포트> <대기초> <명령>..."""
import os, sys, termios, time, select

port, wait, cmds = sys.argv[1], float(sys.argv[2]), sys.argv[3:]
fd = os.open(port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
attrs = termios.tcgetattr(fd)
attrs[0] = 0; attrs[1] = 0; attrs[3] = 0
attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
attrs[4] = attrs[5] = termios.B115200
termios.tcsetattr(fd, termios.TCSANOW, attrs)
for c in cmds:
    os.write(fd, (c + "\n").encode())
    time.sleep(0.05)
end = time.time() + wait
while time.time() < end:
    if select.select([fd], [], [], 0.2)[0]:
        try:
            sys.stdout.write(os.read(fd, 4096).decode(errors="replace")); sys.stdout.flush()
        except BlockingIOError:
            pass
os.close(fd)
