// Copyright (C) 2026 Toitware ApS.

import artemis.cli.firmware show Firmware
import artemis.cli.utils show read-json write-json-to-file
import expect show *
import system
import uuid show Uuid

import .broker show TestBroker
import .cli-device-extract as device-extract
import .utils

// Checks that every device gets the pod of its own group, even if a broker
// doesn't know all devices of the fleet.
main args:
  // We can't create host-devices on Windows.
  if system.platform == system.PLATFORM-WINDOWS: return

  with-fleet --args=args: | fleet/TestFleet |
    pod1-id := upload-pod fleet "pod1"
    fleet.run ["fleet", "group", "add", "--pod", "pod1@latest", "group1"]
    device1 := add-device fleet "group1"

    new-broker := fleet.start-broker "new-broker"
    fleet.run ["fleet", "migration", "start", "--broker", new-broker.name]

    pod1-id = upload-pod fleet "pod1"
    pod2-id := upload-pod fleet "pod2"
    fleet.run ["fleet", "group", "add", "--pod", "pod2@latest", "group2"]
    // The old broker doesn't know this device.
    device2 := add-device fleet "group2"

    // The device IDs are random. Make sure that the new device is first.
    devices-path := "$fleet.fleet-dir/devices.json"
    devices := read-json devices-path
    write-json-to-file --pretty devices-path {
      device2: devices[device2],
      device1: devices[device1],
    }

    fleet.run ["fleet", "roll-out"]

    expect-equals pod1-id (goal-pod new-broker.test-broker device1)
    expect-equals pod2-id (goal-pod new-broker.test-broker device2)
    expect-equals pod1-id (goal-pod fleet.tester.broker device1)

    // Updating a single device doesn't need the old broker to know it either.
    pod2-id = upload-pod fleet "pod2"
    fleet.run ["device", "update", "--device", device2, "pod2@latest"]
    expect-equals pod2-id (goal-pod new-broker.test-broker device2)

upload-pod fleet/TestFleet name/string -> Uuid:
  return device-extract.upload-pod
      --fleet=fleet
      --format="tar"
      --pod-spec={"name": name}

add-device fleet/TestFleet group/string -> string:
  return (fleet.run --json ["fleet", "add-device", "--group", group])["id"]

goal-pod broker/TestBroker device-id/string -> Uuid:
  id := Uuid.parse device-id
  broker.with-cli: | broker-cli |
    goal/Map := (broker-cli.get-devices --device-ids=[id])[id].goal
    return (Firmware.encoded goal["firmware"]).pod-id
  unreachable
