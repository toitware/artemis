// Copyright (C) 2026 Toitware ApS.

import artemis-pkg.artemis
import artemis.service.device show Device
import artemis.service.run.null-pin-trigger show NullPinTriggerManager
import artemis.service.run.null-watchdog show NullWatchdog
import artemis.service.service show run-artemis
import artemis.service.storage show Storage
import expect show *
import system.containers
import watchdog show Watchdog WatchdogServiceClient
import watchdog.provider as watchdog

import .broker
import .utils

/**
Tests that a reboot stops all containers and restarts the device right away.
*/

main arguments:
  // The containers of the device run the image of this test. They get a
  // map as arguments.
  if arguments is Map:
    run-container arguments
    return

  (watchdog.WatchdogServiceProvider --system-watchdog=NullWatchdog).install
  client := (WatchdogServiceClient).open as WatchdogServiceClient
  dog := client.create "toit.io/artemis"
  dog.start --s=10

  with-broker --args=arguments --type="http": | broker/TestBroker |
    test-requested-by-container broker dog
    test-safe-mode broker dog

  // The provider and the backdoor would keep the process running.
  exit 0

run-container arguments/Map:
  if arguments.contains "reboot":
    sleep --ms=500
    artemis.reboot
  while true: sleep --ms=100

test-requested-by-container broker/TestBroker dog/Watchdog:
  // The container that requests the reboot is stopped before the others.
  apps := { "rebooter": container-description { "reboot": true } }
  5.repeat: apps["worker-$it"] = container-description {:}
  expect-quick-reboot broker dog --apps=apps

test-safe-mode broker/TestBroker dog/Watchdog:
  // Artemis leaves the safe mode with a reboot. Only critical containers run in
  // safe mode.
  apps := {:}
  5.repeat: apps["worker-$it"] = container-description {:} --critical
  expect-quick-reboot broker dog --apps=apps --safe-mode

container-description arguments/Map --critical/bool=false -> Map:
  result := {
    "id": "$containers.current",
    "arguments": arguments,
  }
  if critical: result["critical"] = 1
  else: result["triggers"] = { "boot": 1 }
  return result

expect-quick-reboot broker/TestBroker dog/Watchdog --apps/Map --safe-mode/bool=false:
  storage := Storage
  id := random-uuid
  device := Device
      --id=id
      --hardware-id=id
      --organization-id=TEST-ORGANIZATION-UUID
      --storage=storage
      --firmware-state={
        "firmware": "test-firmware",
        "max-offline": 60 * 60,
        "connections": [],
        "apps": apps,
      }
  device.safe-mode-update safe-mode
  broker.backdoor.create-device --device-id=id --state={ "identity": {:} }

  sleep-duration/Duration := with-timeout --ms=20_000:
    run-artemis device broker.server-config
        --recovery-urls=null
        --no-start-ntp
        --watchdog=dog
        --storage=storage
        --pin-trigger-manager=NullPinTriggerManager
  // The next synchronization is only due in an hour.
  expect sleep-duration <= (Duration --s=1)
