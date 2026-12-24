#!/usr/bin/env python3
"""Relay an end-to-end guest SSH stream through an owned live run only."""
import os
import selectors
import socket
import sys

from kvm import Runner, Blocked, check


def relay(connection):
    connection.settimeout(None)
    with selectors.DefaultSelector() as selector:
        selector.register(0, selectors.EVENT_READ)
        selector.register(connection, selectors.EVENT_READ)
        while True:
            for key, _ in selector.select():
                if key.fileobj == 0:
                    data = os.read(0, 65536)
                    if not data:
                        connection.shutdown(socket.SHUT_WR)
                        selector.unregister(0)
                    else:
                        connection.sendall(data)
                else:
                    data = connection.recv(65536)
                    if not data:
                        return
                    view = memoryview(data)
                    while view:
                        view = view[os.write(1, view):]


def main():
    check(len(sys.argv) == 4, 'tunnel requires run ID, owner, and recorded guest IP')
    runner = Runner()
    with runner.locked():
        state = runner.state({'run_id': sys.argv[1], 'owner': sys.argv[2]})
        check(state['status'] in ('starting', 'running') and state.get('power') == 'running', 'guest is not running')
        check(state.get('ip') == sys.argv[3], 'guest IP does not match its live lease')
        connection = socket.create_connection((state['ip'], 22), timeout=8)
    with connection:
        relay(connection)


if __name__ == '__main__':
    try:
        main()
    except (Blocked, OSError, ValueError, KeyError) as error:
        print('BLOCKED: guest tunnel: ' + str(error), file=sys.stderr)
        sys.exit(2)
