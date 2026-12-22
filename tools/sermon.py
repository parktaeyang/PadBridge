#!/usr/bin/env python3
"""동글 상태를 주기적으로 조회해 시각과 함께 기록한다. 사용: sermon.py <포트> <총 초> <로그 파일>"""
import os, sys, termios, time, select

port, total, path = sys.argv[1], float(sys.argv[2]), sys.argv[3]
fd = os.open(port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
attrs = termios.tcgetattr(fd)
attrs[0] = 0; attrs[1] = 0; attrs[3] = 0
attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
attrs[4] = attrs[5] = termios.B115200
termios.tcsetattr(fd, termios.TCSANOW, attrs)
end, nextq, buf, last = time.time() + total, 0, b"", None
with open(path, "a") as out:
    while time.time() < end:
        if time.time() >= nextq:
            os.write(fd, b"?\n"); nextq = time.time() + 3
        if select.select([fd], [], [], 0.3)[0]:
            try: buf += os.read(fd, 4096)
            except BlockingIOError: pass
            while b"\n" in buf:
                ln, buf = buf.split(b"\n", 1)
                ln = ln.decode(errors="replace").strip()
                if ln and ln != last:   # 같은 줄 반복은 생략
                    out.write(time.strftime("%H:%M:%S ") + ln + "\n"); out.flush(); last = ln
os.close(fd)
