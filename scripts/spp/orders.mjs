// Treat an optional table sample like all other model data. Only copy the
// negotiated display fields; never forward paths to files or arbitrary columns.
function label(value, max = 64) {
  return typeof value === 'string' && value.length > 0 && value.length <= max &&
    value.trim() === value && !/\p{Cc}/u.test(value) && value.isWellFormed();
}

export function orderSources(raw, frames) {
  if (!Array.isArray(raw)) return [];
  const known = new Set(frames.map(frame => frame.id));
  const sources = [];
  let remaining = 200;
  for (const table of raw.slice(0, 16)) {
    if (!remaining) break;
    if (!table || !['schedule','feed','dispatch'].includes(table.kind) || !label(table.path, 256) ||
        (table.frameId !== undefined && !known.has(table.frameId)) ||
        !Number.isInteger(table.totalRows) || table.totalRows < 1 || table.totalRows > 2147483647 ||
        typeof table.truncated !== 'boolean' || !Array.isArray(table.rows)) continue;
    const rows = [];
    const cap = Math.min(100, remaining);
    for (const row of table.rows.slice(0, cap)) {
      if (!row || !label(row.reference) || !Number.isInteger(row.quantity) ||
          row.quantity < 1 || row.quantity > 1e9 || (row.line !== undefined && !label(row.line))) continue;
      rows.push({reference: row.reference, quantity: row.quantity, ...(row.line ? {line: row.line} : {})});
    }
    if (!rows.length) continue;
    remaining -= rows.length;
    sources.push({kind: table.kind, path: table.path, ...(table.frameId ? {frameId: table.frameId} : {}),
      totalRows: table.totalRows, truncated: table.truncated || table.rows.length > cap, rows});
  }
  return sources;
}
