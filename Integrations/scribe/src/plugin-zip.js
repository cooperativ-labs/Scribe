// Stored ZIPs with UTF-8 paths and a fixed timestamp, as in Knowledgebase's
// publisher. Entries come from the release source, never from an HTTP request.
const crcTable = Uint32Array.from({ length: 256 }, (_, value) => {
  for (let bit = 0; bit < 8; bit++) value = (value >>> 1) ^ (value & 1 ? 0xedb88320 : 0);
  return value;
});
const dosDate = 33; // 1980-01-01

export function createZip(entries) {
  const local = [];
  const central = [];
  let offset = 0;
  let centralSize = 0;
  for (const [path, content] of entries) {
    const name = Buffer.from(path);
    const data = Buffer.from(content);
    let crc = 0xffffffff;
    for (const byte of data) crc = crcTable[(crc ^ byte) & 0xff] ^ (crc >>> 8);

    const fields = Buffer.alloc(26);
    fields.writeUInt16LE(20, 0); // minimum ZIP version
    fields.writeUInt16LE(0x0800, 2); // UTF-8
    fields.writeUInt16LE(dosDate, 8);
    fields.writeUInt32LE((crc ^ 0xffffffff) >>> 0, 10);
    fields.writeUInt32LE(data.length, 14);
    fields.writeUInt32LE(data.length, 18);
    fields.writeUInt16LE(name.length, 22);

    const header = Buffer.alloc(30);
    header.writeUInt32LE(0x04034b50);
    fields.copy(header, 4);
    local.push(header, name, data);

    const record = Buffer.alloc(46);
    record.writeUInt32LE(0x02014b50);
    record.writeUInt16LE(20, 4);
    fields.copy(record, 6);
    record.writeUInt32LE(offset, 42);
    central.push(record, name);
    centralSize += record.length + name.length;
    offset += header.length + name.length + data.length;
  }

  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50);
  end.writeUInt16LE(entries.length, 8);
  end.writeUInt16LE(entries.length, 10);
  end.writeUInt32LE(centralSize, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...local, ...central, end]);
}
