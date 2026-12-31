// Copyright (C) 2026 Toitware ApS.

import artemis.cli.utils.patch-build show build-trivial-patch
import artemis.service.brokers.broker show BrokerService
import artemis.service.containers show ContainerManager
import artemis.service.device show Device
import artemis.service.run.null-pin-trigger show NullPinTriggerManager
import artemis.service.run.null-watchdog show NullWatchdog
import artemis.service.scheduler show Scheduler
import artemis.service.storage show Storage
import artemis.service.synchronize show SynchronizeJob
import artemis.shared.constants show *
import artemis.shared.server-config show ServerConfigHttp
import crypto.sha256 show sha256
import encoding.base64
import encoding.json
import encoding.ubjson
import expect show *
import http
import io
import log
import net
import system.base.firmware show FirmwareServiceProviderBase FirmwareWriter
import system.services show ServiceResource
import watchdog show Watchdog WatchdogServiceClient
import watchdog.provider as watchdog

import .utils

/**
Tests the time limits for the download of a new firmware.

A slow download must not be interrupted as long as data arrives, and an
  interrupted one must continue where it stopped.
*/

BLOCK-TIMEOUT ::= Duration --ms=500
STEP-TIMEOUT ::= Duration --s=1

// Keeps the watchdogs of the synchronizers alive. They are never stopped.
synchronizers ::= []

main:
  firmware-provider := TestFirmwareProvider
  firmware-provider.install
  (watchdog.WatchdogServiceProvider --system-watchdog=NullWatchdog).install
  client := (WatchdogServiceClient).open as WatchdogServiceClient
  dog := client.create "toit.io/artemis"

  network := net.open
  server := SlowServer network
  test-slow server firmware-provider dog
  test-silent server firmware-provider dog
  test-trickle server firmware-provider dog
  test-no-answer server firmware-provider dog

  // The providers and the server would keep the process running.
  exit 0

/** Data that arrives slowly but steadily for longer than a step may take. */
test-slow server/SlowServer provider/TestFirmwareProvider dog/Watchdog:
  synchronizer := create-synchronizer server dog
  server.on-download = :: | writer/io.Writer patch/ByteArray |
    List.chunk-up 0 patch.size (patch.size / 25): | from to |
      writer.write patch[from..to] --flush
      sleep --ms=100
  elapsed := Duration.of: run-with-upgrade synchronizer
  expect elapsed > STEP-TIMEOUT * 2
  expect-equals 1 provider.upgrades
  expect-equals (server.content + server.checksum) provider.written

/** A connection that dies in the middle of the download. */
test-silent server/SlowServer provider/TestFirmwareProvider dog/Watchdog:
  provider.reset
  storage := Storage
  synchronizer := create-synchronizer server dog --storage=storage
  server.on-download = :: | writer/io.Writer patch/ByteArray |
    writer.write patch[..patch.size / 2] --flush
    sleep --ms=20_000
  expect-interrupted synchronizer provider --min=BLOCK-TIMEOUT --max=(Duration --s=5)

  // The next attempt continues with the rest.
  server.on-download = :: | writer/io.Writer patch/ByteArray |
    writer.write patch --flush
  run-with-upgrade synchronizer
  expect server.offsets.last > 0
  expect-equals 1 provider.upgrades
  expect-equals (server.content + server.checksum) provider.written

/** A server that delivers, but so slowly that it would never finish. */
test-trickle server/SlowServer provider/TestFirmwareProvider dog/Watchdog:
  provider.reset
  synchronizer := create-synchronizer server dog --total-timeout=(Duration --s=3)
  server.on-download = :: | writer/io.Writer patch/ByteArray |
    middle := patch.size / 2
    writer.write patch[..middle] --flush
    patch[middle..].do:
      writer.write #[it] --flush
      sleep --ms=50
  expect-interrupted synchronizer provider --min=(Duration --s=3) --max=(Duration --s=6)

  server.on-download = :: | writer/io.Writer patch/ByteArray |
    writer.write patch --flush
  run-with-upgrade synchronizer
  expect server.offsets.last > 0
  expect-equals 1 provider.upgrades

/** A server that accepts the request but doesn't respond. */
test-no-answer server/SlowServer provider/TestFirmwareProvider dog/Watchdog:
  provider.reset
  synchronizer := create-synchronizer server dog
  server.is-answering-downloads = false
  try:
    expect-interrupted synchronizer provider --min=BLOCK-TIMEOUT --max=(Duration --s=5)
  finally:
    server.is-answering-downloads = true

run-with-upgrade synchronizer/SynchronizeJob:
  // A real device restarts before the exception gets here.
  exception := catch --unwind=(: it != "FIRMWARE_UPGRADE"): synchronizer.run
  expect-equals "FIRMWARE_UPGRADE" exception

expect-interrupted synchronizer/SynchronizeJob provider/TestFirmwareProvider
    --min/Duration
    --max/Duration:
  elapsed := Duration.of:
    with-timeout --ms=20_000: synchronizer.run
  expect min <= elapsed <= max
  expect-equals 0 provider.upgrades

create-synchronizer server/SlowServer dog/Watchdog -> SynchronizeJob
    --storage/Storage=Storage
    --total-timeout/Duration=(Duration --s=30):
  id := random-uuid
  device := Device
      --id=id
      --hardware-id=id
      --organization-id=id
      --storage=storage
      --firmware-state={
        "firmware": encode-firmware (ByteArray 16) --checksum=(ByteArray 32),
        "max-offline": 60 * 60,
      }
  device.checkpoint-update null
  scheduler := Scheduler log.default device --watchdog=dog
  synchronizer := SynchronizeJob
      log.default
      device
      ContainerManager log.default scheduler NullPinTriggerManager
      BrokerService log.default server.config
      []
      null
      --storage=storage
      --step-timeout=STEP-TIMEOUT
      --firmware-response-timeout=BLOCK-TIMEOUT
      --firmware-block-timeout=BLOCK-TIMEOUT
      --firmware-total-timeout=total-timeout
  scheduler.add-job synchronizer
  synchronizers.add synchronizer
  return synchronizer

encode-firmware content/ByteArray --checksum/ByteArray -> string:
  parts := ubjson.encode [{ "from": 0, "to": content.size, "hash": sha256 content }]
  return base64.encode
      ubjson.encode {
        "device-specific": ubjson.encode { "parts": parts },
        "checksum": checksum,
      }

/** A broker for a single firmware. The test controls how it's delivered. */
class SlowServer:
  content/ByteArray
  checksum ::= ByteArray 32: it
  config/ServerConfigHttp
  is-answering-downloads/bool := true
  /** Called with a writer and the requested part of the patch. */
  on-download/Lambda? := null
  /** The offsets that the device requested. */
  offsets ::= []

  constructor network/net.Client:
    // Has several checkpoints.
    content = ByteArray 100_000: it * 7 + it / 256
    socket := network.tcp-listen 0
    config = ServerConfigHttp "test"
        --host="localhost"
        --port=socket.local-address.port
        --path="/"
        --poll-interval=Duration --ms=100
        --use-tls=false
        --root-certificate-ders=null
        --device-headers=null
        --admin-headers=null
    server := http.Server --max-tasks=8
    task --background::
      server.listen socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
        // The device closes the connection when it gives up.
        catch: handle_ request writer

  handle_ request/http.RequestIncoming writer/http.ResponseWriter:
    encoded := request.body.read-all
    command := encoded[0]
    if command != COMMAND-DOWNLOAD_:
      goal := { "firmware": encode-firmware content --checksum=checksum }
      writer.out.write
          json.encode (command == COMMAND-GET-GOAL_ ? goal : null)
      return

    offset/int := (json.decode encoded[1..])["offset"]
    offsets.add offset
    if not is-answering-downloads:
      sleep --ms=20_000
      return
    buffer := io.Buffer
    (build-trivial-patch content).do: buffer.write it
    patch := buffer.bytes[offset..]
    writer.headers.set "Content-Length" "$patch.size"
    writer.write-headers (offset == 0 ? http.STATUS-OK : http.STATUS-PARTIAL-CONTENT)
    on-download.call writer.out patch

/** A firmware service that keeps the new firmware in memory. */
class TestFirmwareProvider extends FirmwareServiceProviderBase:
  upgrades/int := 0
  written/ByteArray := #[]

  constructor:
    super "test/firmware" --major=0 --minor=1

  reset -> none:
    upgrades = 0
    written = #[]

  is-validation-pending -> bool: return false
  is-rollback-possible -> bool: return false
  validate -> bool: return false
  upgrade -> none: upgrades++
  rollback -> none: unreachable
  config-ubjson -> ByteArray: return #[]
  config-entry key/string -> any: return null
  content -> ByteArray?: return null
  uri -> string?: return null

  firmware-writer-open client/int from/int to/int -> FirmwareWriter:
    written = written[..from]
    return TestFirmwareWriter this client

class TestFirmwareWriter extends ServiceResource implements FirmwareWriter:
  provider_/TestFirmwareProvider

  constructor .provider_ client/int:
    super provider_ client

  write bytes/ByteArray -> int:
    provider_.written += bytes
    return bytes.size

  pad size/int value/int -> int:
    return write (ByteArray size --initial=value)

  flush -> int: return 0
  commit checksum/ByteArray? -> none:
  on-closed -> none:
