#!/usr/bin/env python3
"""
DFPulse Mock Streamer (Phase 5: Map Geometry & Fort Scale)
Simulates a live DFHack connection streaming both:
  1. Map Geometry (DFPM packets): 50-Z-level megafortress with central stair core, halls, and rooms.
  2. Unit Positions (DFPV packets): 200+ citizens with goals and real-time movement.
"""

import socket
import struct
import time
import math
import argparse
import random

PORT = 5005
HOST = "127.0.0.1"

# TileKind enum mapping
KIND_SOLID = 0
KIND_FLOOR = 1
KIND_OPEN = 2
KIND_UP_STAIR = 3
KIND_DOWN_STAIR = 4
KIND_UPDOWN_STAIR = 5
KIND_RAMP = 6

def build_megafortress_map(floors=50):
    """
    Builds a synthetic 3D megafortress layout:
      - Central 2x2 staircase column from z=0 to z=floors-1
      - Hallways on every floor from x=0..20, y=0
      - Meeting halls / workshops on select floors
    """
    tiles = []

    for z in range(floors):
        # 1. Central stair shaft at (0, 0, z) and (1, 0, z)
        tiles.append((0, 0, z, KIND_UPDOWN_STAIR))
        tiles.append((1, 0, z, KIND_UPDOWN_STAIR))

        # 2. Main hallway along X
        for x in range(2, 22):
            tiles.append((x, 0, z, KIND_FLOOR))

        # 3. Side rooms / workshops on even floors
        if z % 2 == 0:
            for y in range(1, 9):
                tiles.append((10, y, z, KIND_FLOOR))
                tiles.append((18, y, z, KIND_FLOOR))

        # 4. Large dining/meeting halls on every 10th floor
        if z % 10 == 0:
            for rx in range(12, 17):
                for ry in range(10, 16):
                    tiles.append((rx, ry, z, KIND_FLOOR))

    return tiles

def send_map_tiles(sock, tiles):
    """Sends tiles in chunks of up to 4000 tiles per DFPM packet."""
    chunk_size = 4000
    total = len(tiles)
    print(f"[*] Streaming {total} fortress tiles across multiple floors...")

    for i in range(0, total, chunk_size):
        chunk = tiles[i:i + chunk_size]
        is_first = (i == 0)
        flags = 1 if is_first else 0

        # Header: 'DFPM' (4s), count (H), flags (H)
        header = struct.pack("<4sHH", b"DFPM", len(chunk), flags)
        body = bytearray()

        for (x, y, z, kind) in chunk:
            # Tile: x (H), y (H), z (h), kind (B), reserved (B)
            body.extend(struct.pack("<HHhBB", x, y, z, kind, 0))

        sock.sendall(header + body)
        time.sleep(0.01)

    print(f"[+] Map sync complete: {total} tiles delivered.")

class Citizen:
    def __init__(self, uid, max_floors):
        self.id = uid
        self.max_floors = max_floors
        # Random initial position
        self.z = random.randint(0, max_floors - 1)
        self.x = float(random.randint(0, 15))
        self.y = 0.0
        # Behavior type: 0 = commuter, 1 = hall worker, 2 = idle
        self.role = random.choice(["commuter", "worker", "idle"])
        self.target_z = random.randint(0, max_floors - 1)
        self.target_x = float(random.randint(0, 20))
        self.goal = 0

    def update(self):
        if self.role == "commuter":
            # Climb/descend central stairs
            self.goal = 1 # Hauling/Work
            if abs(self.x) > 0.5:
                # Move towards stairwell at x=0
                self.x += -0.2 if self.x > 0 else 0.2
            else:
                self.x = 0.0
                if self.z < self.target_z:
                    self.z += 1
                elif self.z > self.target_z:
                    self.z -= 1
                else:
                    self.target_z = random.randint(0, self.max_floors - 1)
        elif self.role == "worker":
            # Walk back and forth along hallways
            self.goal = random.choice([2, 5, 8])
            if abs(self.x - self.target_x) > 0.3:
                self.x += 0.2 if self.target_x > self.x else -0.2
            else:
                self.target_x = float(random.randint(2, 20))
        else: # idle
            self.goal = 0 # Idle
            # Small jitter around meeting hall
            if random.random() < 0.1:
                self.x = 14.0 + random.uniform(-1.5, 1.5)
                self.y = 12.0 + random.uniform(-1.5, 1.5)

def main():
    parser = argparse.ArgumentParser(description="DFPulse Mock Streamer")
    parser.add_argument("--count", type=int, default=200, help="Number of citizens (default: 200)")
    parser.add_argument("--floors", type=int, default=50, help="Number of Z-levels (default: 50)")
    parser.add_argument("--duration", type=int, default=0, help="Run duration in seconds (0 = infinite)")
    parser.add_argument("--interval", type=float, default=0.033, help="Packet interval in seconds (default: ~30Hz)")
    args = parser.parse_args()

    print(f"Connecting to DFPulse at {HOST}:{PORT}...")
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.connect((HOST, PORT))
    except Exception as e:
        print(f"[-] Connection failed: {e}")
        print("    Make sure DFPulse is running first (`run.bat` or `zig-out\\bin\\DFPulse.exe`).")
        return

    print("[+] Connected to DFPulse!")

    # 1. Stream Fortress Map
    tiles = build_megafortress_map(args.floors)
    send_map_tiles(s, tiles)

    # 2. Spawn Citizens
    citizens = [Citizen(i + 1, args.floors) for i in range(args.count)]
    print(f"[*] Simulating {len(citizens)} citizens across {args.floors} Z-levels...")

    start_time = time.time()
    tick = 0

    try:
        while True:
            if args.duration > 0 and (time.time() - start_time) > args.duration:
                break

            # Update positions
            for c in citizens:
                c.update()

            # Pack DFPV payload
            # Header: 'DFPV' (4s), count (H), reserved (H)
            header = struct.pack("<4sHH", b"DFPV", len(citizens), 0)
            body = bytearray()

            for c in citizens:
                ix = int(round(c.x))
                iy = int(round(c.y))
                iz = int(c.z)
                body.extend(struct.pack("<IHHhH", c.id, ix, iy, iz, c.goal))

            s.sendall(header + body)
            tick += 1

            if tick % 150 == 0:
                elapsed = time.time() - start_time
                fps = tick / elapsed if elapsed > 0 else 0
                print(f"[+] Tick {tick} | {len(citizens)} citizens | {args.floors} floors | {fps:.1f} pkt/s")

            time.sleep(args.interval)

    except KeyboardInterrupt:
        print("\n[*] Stopping stream...")
    finally:
        s.close()
        print("[+] Stream closed gracefully.")

if __name__ == "__main__":
    main()
