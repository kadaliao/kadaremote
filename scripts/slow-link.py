#!/usr/bin/env python3
"""slow-link.py <port> <to port> <bytes per second>

Passes TCP connections on to another port of this Mac, and what comes back no faster than told:
the way a computer looks that can only be reached through a relay far away."""
import asyncio
import sys

port, to, rate = map(int, sys.argv[1:])


async def pump(reader, writer, rate=None):
    try:
        while data := await reader.read(16384):
            writer.write(data)
            await writer.drain()
            if rate:
                await asyncio.sleep(len(data) / rate)
    except OSError:
        pass
    finally:
        writer.close()


async def serve(reader, writer):
    try:
        back, on = await asyncio.open_connection("127.0.0.1", to)
    except OSError:
        return writer.close()
    await asyncio.gather(pump(reader, on), pump(back, writer, rate))


async def main():
    async with await asyncio.start_server(serve, "127.0.0.1", port) as server:
        await server.serve_forever()

asyncio.run(main())
