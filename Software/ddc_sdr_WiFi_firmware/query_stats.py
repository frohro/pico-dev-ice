#!/usr/bin/env python3
"""Poll the Pico W DDC SDR extended stats (EF FE CD) and print per-second deltas.

Run this while SDR++ is streaming. Counters that should stay at 0 when audio is clean:
  udp_err, pbuf_fail, ring_overruns, pio_stalls
Ring fill is how many 126-sample packets are queued waiting for WiFi (64 = full / dropping).
"""
import socket, struct, sys, time

ip = sys.argv[1] if len(sys.argv) > 1 else "192.168.1.191"
names = ["push_calls", "pkts_sent", "udp_err", "pbuf_fail", "max_send_us", "last_send_us",
         "ring_overruns", "dma_irqs", "pio_stalls", "ring_fill", "ring_max_fill", "stall_seq"]
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.settimeout(1.0)
prev = None
while True:
    try:
        sock.sendto(bytes([0xEF, 0xFE, 0xCD]), (ip, 1024))
        data, _ = sock.recvfrom(256)
    except socket.timeout:
        print("no reply"); continue
    if len(data) < 48:
        print("short reply (old firmware?)", len(data)); time.sleep(1); continue
    v = dict(zip(names, struct.unpack("<12I", data[:48])))
    if prev:
        d = {k: v[k] - prev[k] for k in ("pkts_sent", "udp_err", "pbuf_fail", "ring_overruns", "pio_stalls")}
        print(f"pkts/s={d['pkts_sent']:4d} (want ~381 @48k / ~762 @96k)  udp_err+={d['udp_err']} "
              f"pbuf_fail+={d['pbuf_fail']} overruns+={d['ring_overruns']} pio_stalls+={d['pio_stalls']}  "
              f"ring_fill={v['ring_fill']} (max {v['ring_max_fill']})  max_send_us={v['max_send_us']}")
    prev = v
    time.sleep(1)
