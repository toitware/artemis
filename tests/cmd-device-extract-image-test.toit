// Copyright (C) 2026 Toitware ApS.

// ARTEMIS_TEST_FLAGS: ARTEMIS BROKER

import artemis.cli.utils show write-blob-to-file
import expect show *
import host.file
import io show LITTLE-ENDIAN

import .cli-device-extract
import .utils

PARTITION-TABLE ::= """
  # Name,   Type, SubType,  Offset,    Size
  secure,   0x42, 0x00,     0x009000,  0x004000,
  otadata,  data, ota,              ,  0x002000,
  phy_init, data, phy,              ,  0x001000,
  ota_0,    app,  ota_0,            ,  0x1c0000,
  ota_1,    app,  ota_1,            ,  0x1c0000,
  nvs,      data, nvs,              ,  0x010000,
  programs, 0x40, 0x00,             ,  0x060000, encrypted
  """

/**
Tests that the partition table of a pod is used when a full image is extracted.
*/

main args/List:
  with-fleet --args=args --count=0: | fleet/TestFleet |
    table-path := "$fleet.tester.tmp-dir/partitions.csv"
    write-blob-to-file table-path PARTITION-TABLE

    config := create-extract-device
        --format="image"
        --fleet=fleet
        --files={:}
        --pod-spec={ "partitions": "file://$table-path" }

    image := file.read-contents config.path
    // The table starts at 0x8000. Each entry has 32 bytes: magic (2), type, subtype,
    // offset (4), size (4), name (16), and flags (4).
    sizes := {:}
    for i := 0x8000; image[i] == 0xaa and image[i + 1] == 0x50; i += 32:
      name := image[i + 12 .. i + 28]
      end := name.index-of 0
      sizes[name[..end < 0 ? name.size : end].to-string] = LITTLE-ENDIAN.uint32 image (i + 8)
    expect-equals 0x1c0000 sizes["ota_0"]
    expect-equals 0x60000 sizes["programs"]
