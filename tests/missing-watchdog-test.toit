// Copyright (C) 2026 Toitware ApS.

import artemis.service.device show Device
import artemis.service.run.null-pin-trigger show NullPinTriggerManager
import artemis.service.run.null-watchdog show NullWatchdog
import artemis.service.service show run-artemis
import artemis.service.storage show Storage
import expect show *
import log
import watchdog show WatchdogServiceClient
import watchdog.api.service show WatchdogService
import watchdog.provider as watchdog

import .broker
import .utils

/**
Tests that a device leaves the safe mode if it can't create the watchdog for the
  synchronization.
*/

main args:
  (FailingWatchdogProvider).install
  client := (WatchdogServiceClient).open as WatchdogServiceClient
  dog := client.create "toit.io/artemis"
  dog.start --s=30

  messages := RecordingTarget
  log.set-default (log.Logger log.INFO-LEVEL messages)

  with-broker --args=args --type="http": | broker/TestBroker |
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
          "apps": {:},
        }
    device.safe-mode-update true
    broker.backdoor.create-device --device-id=id --state={ "identity": {:} }

    with-timeout --ms=30_000:
      run-artemis device broker.server-config
          --recovery-urls=null
          --no-start-ntp
          --watchdog=dog
          --storage=storage
          --pin-trigger-manager=NullPinTriggerManager
    expect (messages.recorded.contains "safe mode: synchronization succeeded; rebooting")

  // The backdoor would keep the process running.
  exit 0

/** A watchdog service that only has room for one watchdog. */
class FailingWatchdogProvider extends watchdog.WatchdogServiceProvider:
  constructor:
    super --system-watchdog=NullWatchdog

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == WatchdogService.CREATE-INDEX and arguments[0] != "toit.io/artemis": throw "OUT_OF_MEMORY"
    return super index arguments --gid=gid --client=client

class RecordingTarget implements log.Target:
  recorded ::= []

  log level/int message/string names/List? keys/List? values/List? -> none:
    recorded.add message
