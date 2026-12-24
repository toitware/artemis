// Copyright (C) 2026 Toitware ApS.

import artemis.cli.cache show cache-key-sdk
import artemis.cli.utils show write-blob-to-file
import cli show DirectoryStore
import expect show *

import .broker show ToitHttpBackdoor
import .utils

OLD-SDK-VERSION ::= "v2.0.0-alpha.198"

// Installs a container on a device that is about to switch to another SDK.
main args:
  with-fleet --args=args --count=1: | fleet/TestFleet |
    tester := fleet.tester
    device/FakeDevice := fleet.devices.values[0]

    // The old SDK must not be used. Avoid downloading it.
    tester.cli.cache.get-directory-path (cache-key-sdk --version=OLD-SDK-VERSION):
      | store/DirectoryStore |
        store.with-tmp-directory: | tmp-dir/string | store.move tmp-dir

    // The device still runs the old firmware, but there is a goal with a new one.
    old-firmware := build-encoded-firmware --device=device.device_ --sdk-version=OLD-SDK-VERSION
    new-firmware := build-encoded-firmware --device=device.device_ --sdk-version=TEST-SDK-VERSION
    server := (tester.broker.backdoor as ToitHttpBackdoor).server
    id := "$device.alias-id"
    server.report-state {
      "_device_id": id,
      "_state": {"firmware-state": {"firmware": old-firmware}},
    }
    server.update-goal {
      "_device_id": id,
      "_goal": {"firmware": new-firmware},
    }

    hello-path := "$tester.tmp-dir/hello.toit"
    write-blob-to-file hello-path """main: print "hello world"\n"""
    fleet.run ["device", "container", "install", "--device", id, "hello", hello-path]

    goal := server.get-goal {"_device_id": id}
    expect-equals new-firmware goal["firmware"]
    expect (goal["apps"].contains "hello")
