// Copyright (C) 2026 Toitware ApS.

import artemis.cli.utils show random-uuid read-json write-json-to-file
import artemis.shared.constants show COMMAND-NOTIFY-BROKER-CREATED_
import expect show *

import .broker show ToitHttpBackdoor
import .utils

// Checks that adding devices keeps the changes that another command made to
// the devices file in the meantime.
main args:
  with-fleet --args=args: | fleet/TestFleet |
    devices-path := "$fleet.fleet-dir/devices.json"
    other-ids := []
    // Act as another command while the CLI registers a new device.
    broker := (fleet.tester.broker.backdoor as ToitHttpBackdoor).server
    broker.listeners.add:: | when/string command/int |
      if when == "pre" and command == COMMAND-NOTIFY-BROKER-CREATED_:
        other-id := "$random-uuid"
        other-ids.add other-id
        devices := read-json devices-path
        devices[other-id] = {"name": "other-$other-ids.size"}
        write-json-to-file --pretty devices-path devices

    added := fleet.run --json ["fleet", "add-device", "--name", "mine"]
    devices := read-json devices-path
    expect-equals "mine" devices[added["id"]]["name"]
    expect-equals "other-1" devices[other-ids[0]]["name"]

    fleet.run ["fleet", "add-devices", "--output-directory", fleet.fleet-dir, "2"]
    expect-equals 3 other-ids.size
    devices = read-json devices-path
    expect-equals 6 devices.size
    other-ids.do: expect (devices.contains it)
