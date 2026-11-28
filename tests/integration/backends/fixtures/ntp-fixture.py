# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.

"""NTP servers that are wrong on purpose, for the ntp pack's tests.

    ntp-fixture.py <first port> <stop file>

On 127.0.0.1, UDP, from <first port> on, each answering every request the
way its trouble says:

    +0  5 seconds ahead (stratum 2)
    +1  120 seconds behind (stratum 3)
    +2  not synchronised itself (leap indicator 3, stratum 16)
    +3  a kiss of death: stratum 0, code RATE
    +4  not NTP: a line of text
    +5  silent: reads every request, answers none

Runs until <stop file> exists. Standard library only: SSH tunnels carry no
UDP, so each test machine runs its own.
"""

import os
import select
import socket
import struct
import sys
import time

NTP_EPOCH = 2208988800


def ntp_time(t):
    secs = int(t)
    frac = int((t - secs) * 4294967296) & 0xFFFFFFFF
    return struct.pack('!II', (secs + NTP_EPOCH) & 0xFFFFFFFF, frac)


def answer(kind, req, now):
    version = (req[0] >> 3) & 7 or 4
    if kind == 'text':
        return b'not ntp\n'
    li, stratum, ref, shift = 0, 2, b'GPS\x00', 0.0
    if kind == 'ahead':
        shift = 5.0
    elif kind == 'behind':
        stratum, ref, shift = 3, b'\x0a\x00\x00\x01', -120.0
    elif kind == 'unsync':
        li, stratum, ref = 3, 16, b'INIT'
    elif kind == 'kiss':
        li, stratum, ref = 3, 0, b'RATE'
    t = now + shift
    head = struct.pack('!BBbb', (li << 6) | (version << 3) | 4, stratum, 6, -20)
    return (head + struct.pack('!II', 0, 0) + ref + ntp_time(t - 1) + req[40:48]
            + ntp_time(t) + ntp_time(time.time() + shift))


def main():
    first, stop = int(sys.argv[1]), sys.argv[2]
    kinds = ['ahead', 'behind', 'unsync', 'kiss', 'text', 'silent']
    socks = {}
    for i, kind in enumerate(kinds):
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind(('127.0.0.1', first + i))
        socks[s] = kind
    print('ntp-fixture: on 127.0.0.1:%d to %d' % (first, first + len(kinds) - 1), flush=True)
    while not os.path.exists(stop):
        ready, _, _ = select.select(list(socks), [], [], 0.5)
        for s in ready:
            req, peer = s.recvfrom(512)
            now = time.time()
            kind = socks[s]
            if kind == 'silent' or len(req) < 48:
                continue
            s.sendto(answer(kind, req, now), peer)


if __name__ == '__main__':
    main()
