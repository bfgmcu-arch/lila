#!/usr/bin/env python3
"""Lightweight Redis <-> UCI engine bridge for playing vs AI on Render."""

from concurrent.futures import ThreadPoolExecutor
import os
import shutil
import subprocess
import sys
import time
import redis

REDIS_URI = os.environ.get("REDIS_URI", "redis://127.0.0.1:6379")
STOCKFISH_BIN = shutil.which("stockfish") or "/usr/games/stockfish"
FAIRY_BIN = shutil.which("fairy-stockfish") or "/usr/games/fairy-stockfish"
FRUIT_BIN = shutil.which("fruit") or "/usr/games/fruit"
GLAURUNG_BIN = shutil.which("glaurung") or "/usr/games/glaurung"

FAIRY_VARIANTS = {
    "crazyhouse": "crazyhouse",
    "antichess": "antichess",
    "atomic": "atomic",
    "horde": "horde",
    "kingOfTheHill": "kingofthehill",
    "racingKings": "racingkings",
    "threeCheck": "3check",
}

# Map Lichess AI level (1..8) -> (Skill Level 0..20, depth or None, movetime ms)
LEVEL_PROFILE = {
    1: (0, 2, 50),
    2: (3, 3, 80),
    3: (6, 5, 120),
    4: (9, 7, 200),
    5: (12, 9, 300),
    6: (15, 12, 500),
    7: (18, 15, 750),
    8: (20, None, 1000),
}


def compute_sign(moves: str) -> str:
    uci = moves.split()
    return " ".join(uci[-5:])[-20:].replace(" ", "")


def pick_engine(variant: str, low_mem: bool) -> tuple[str, list[str]]:
    if variant in FAIRY_VARIANTS and os.path.exists(FAIRY_BIN):
        return FAIRY_BIN, [
            "setoption name Threads value 1",
            "setoption name Hash value 4",
            f"setoption name UCI_Variant value {FAIRY_VARIANTS[variant]}",
        ]

    if low_mem:
        if variant == "chess960" and os.path.exists(GLAURUNG_BIN):
            return GLAURUNG_BIN, [
                "setoption name Threads value 1",
                "setoption name Hash value 4",
                "setoption name OwnBook value false",
                "setoption name UCI_Chess960 value true",
            ]
        if os.path.exists(FRUIT_BIN):
            return FRUIT_BIN, [
                "setoption name Hash value 4",
                "setoption name OwnBook value false",
            ]

    opts = [
        "setoption name Threads value 1",
        f"setoption name Hash value {8 if low_mem else 16}",
    ]
    if variant == "chess960":
        opts.append("setoption name UCI_Chess960 value true")
    return STOCKFISH_BIN, opts


def think_bestmove(level: int, variant: str, initial_fen: str, moves: str) -> str | None:
    low_mem = os.environ.get("LOW_MEM_AI", "false") == "true"
    engine_bin, base_opts = pick_engine(variant, low_mem)
    if not os.path.exists(engine_bin):
        return None

    skill, depth, movetime = LEVEL_PROFILE.get(max(1, min(8, level)), (10, 8, 250))

    cmds = ["uci", *base_opts]
    if engine_bin in (STOCKFISH_BIN, FAIRY_BIN):
        cmds.append(f"setoption name Skill Level value {skill}")
    cmds.append("isready")

    pos = f"position fen {initial_fen}" if initial_fen else "position startpos"
    if moves:
        pos += f" moves {moves}"
    cmds.append(pos)
    go_cmd = f"go depth {depth} movetime {movetime}" if depth else f"go movetime {movetime}"
    cmds.append(go_cmd)

    proc = subprocess.Popen(
        [engine_bin],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        bufsize=1,
    )
    try:
        assert proc.stdin and proc.stdout
        for line in cmds[:-2]:
            proc.stdin.write(line + "\n")
        proc.stdin.flush()

        for raw in proc.stdout:
            if raw.strip() == "readyok":
                break

        proc.stdin.write(cmds[-2] + "\n")
        proc.stdin.write(cmds[-1] + "\n")
        proc.stdin.flush()

        bestmove = None
        for raw in proc.stdout:
            line = raw.strip()
            if line.startswith("bestmove "):
                parts = line.split()
                if len(parts) >= 2 and parts[1] != "(none)":
                    bestmove = parts[1]
                break
        return bestmove
    finally:
        try:
            if proc.stdin:
                proc.stdin.write("quit\n")
                proc.stdin.flush()
        except OSError:
            pass
        try:
            proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            proc.kill()


def handle_work(client: redis.Redis, payload: str) -> None:
    parts = payload.split(";", 5)
    if len(parts) != 6:
        return
    game_id, level_s, _clock_s, variant, initial_fen, moves = parts
    try:
        level = int(level_s)
    except ValueError:
        level = 4

    bestmove = think_bestmove(level, variant.strip(), initial_fen.strip(), moves.strip())
    if bestmove:
        sign = compute_sign(moves)
        client.publish("fishnet-in", f"{game_id} {sign} {bestmove}")


def main() -> None:
    try:
        os.nice(5)
    except OSError:
        pass

    while True:
        try:
            client = redis.from_url(REDIS_URI, decode_responses=True)
            client.ping()
            break
        except Exception as exc:
            print(f"[fishnet_ai] Waiting for Redis ({exc})...", file=sys.stderr, flush=True)
            time.sleep(1)

    low_mem = os.environ.get("LOW_MEM_AI", "false") == "true"
    engine = FRUIT_BIN if (low_mem and os.path.exists(FRUIT_BIN)) else STOCKFISH_BIN
    print(f"[fishnet_ai] Connected to Redis; engine={engine} low_mem={low_mem}", flush=True)
    client.publish("fishnet-in", "start")

    pubsub = client.pubsub(ignore_subscribe_messages=True)
    pubsub.subscribe("fishnet-out")

    with ThreadPoolExecutor(max_workers=1) as pool:
        for msg in pubsub.listen():
            data = msg.get("data")
            if isinstance(data, str) and data:
                pool.submit(handle_work, client, data)


if __name__ == "__main__":
    main()
