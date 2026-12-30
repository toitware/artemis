// Copyright (C) 2026 Toitware ApS.

import artemis.service.brokers.http.connection show HttpSecurityStore_
import artemis.service.device show Device
import artemis.service.run.null-pin-trigger show NullPinTriggerManager
import artemis.service.run.null-watchdog show NullWatchdog
import artemis.service.service show run-artemis
import artemis.service.storage show Storage
import expect show *
import system.containers
import system.storage as system-storage
import watchdog show Watchdog WatchdogServiceClient
import watchdog.provider as watchdog

import .broker show ToitHttpBackdoor TestBroker with-broker
import .utils

/**
Tests that Artemis still works if containers have filled up the RTC memory or
  the flash.
*/

main args:
  (watchdog.WatchdogServiceProvider --system-watchdog=NullWatchdog).install
  client := (WatchdogServiceClient).open as WatchdogServiceClient
  dog := client.create "toit.io/artemis"
  dog.start --s=10

  // Must be run first, as the RTC memory is never freed.
  with-full-flash:
    test-flash-storage
    with-broker --args=args --type="http": | broker/TestBroker |
      test-synchronization broker dog

  bucket := system-storage.Bucket.open --ram "container"
  [100, 10, 1].do: | size/int | fill bucket --value-size=size

  test-storage
  test-session-data
  with-broker --args=args --type="http": | broker/TestBroker |
    test-synchronization broker dog

  // The watchdog provider and the broker would keep the process running.
  exit 0

fill bucket/system-storage.Bucket --value-size/int:
  1000.repeat: | index/int |
    exception := catch: bucket["$value-size-$index"] = ByteArray value-size
    if exception:
      expect-equals "OUT_OF_SPACE" exception
      return
  unreachable

/** Calls the $block while there is no space in the flash. */
with-full-flash [block]:
  writers := []
  for size := 128 * 1024 * 1024; size >= 4096; size /= 2:
    // Two of each size, since the available size isn't a power of two.
    2.repeat: catch: writers.add (containers.ContainerImageWriter size)
  try:
    block.call
  finally:
    writers.do: it.close

test-flash-storage:
  storage := Storage
  storage.flash-store "key" "value"
  expect-null (storage.flash-load "key")

test-storage:
  storage := Storage
  storage.ram-store "key" "value"
  expect-equals "value" (storage.ram-load "key")
  storage.ram-store "key" "value2"
  expect-equals "value2" (storage.ram-load "key")
  storage.ram-store "key" null
  expect-null (storage.ram-load "key")

test-session-data:
  store := HttpSecurityStore_
  store.store-session-data "localhost" 443 (ByteArray 200)
  expect-null (store.retrieve-session-data "localhost" 443)

test-synchronization broker/TestBroker dog/Watchdog:
  id := random-uuid
  storage := Storage
  device := Device
      --id=id
      --hardware-id=id
      --organization-id=TEST-ORGANIZATION-UUID
      --storage=storage
      --firmware-state={
        "firmware": "test-firmware",
        "max-offline": 60 * 60,
        "connections": [],
      }
  // Forget the last test.
  device.scheduler-job-states-update null
  (broker.backdoor as ToitHttpBackdoor).server.update-goal {
    "_device_id": "$id",
    "_goal": {
      "firmware": "test-firmware",
      "max-offline": 30 * 60,
      "connections": [],
    },
  }
  broker.backdoor.create-device --device-id=id --state={ "identity": {:} }

  sleep-duration/Duration := with-timeout --ms=20_000:
    run-artemis device broker.server-config
        --recovery-urls=null
        --no-start-ntp
        --watchdog=dog
        --storage=storage
        --pin-trigger-manager=NullPinTriggerManager
  // The device has reached its goal and only wakes up for the next synchronization.
  expect-equals (Duration --m=30) device.max-offline
  expect sleep-duration > (Duration --m=25)
