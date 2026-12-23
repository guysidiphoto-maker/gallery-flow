// face-search-rows.test.ts — rows from the face-search function reach the grid
// whether or not the gallery delivers originals; malformed rows never do.
//   npx tsx tests/face-search-rows.test.ts

import assert from 'node:assert/strict'
import { isServerImageRow } from '../src/features/viewer/face-search/serverImageRow'

const webOnly = {
  id: 'img-1', filename: 'a.jpg', storage_path: 'b/g/web/a.jpg', original_uploaded: true,
  thumbnail_path: 'b/g/thumbs/a.jpg', is_top_pick: false, sort_order: 0, section_id: 'sec-1',
}

assert.equal(isServerImageRow(webOnly), true, 'web-quality gallery: original_path is omitted')
assert.equal(isServerImageRow({ ...webOnly, original_path: null }), true, 'null original_path')
assert.equal(isServerImageRow({ ...webOnly, original_path: 'b/g/originals/a.jpg' }), true, 'original-quality gallery')
assert.equal(isServerImageRow({ ...webOnly, original_path: 42 }), false, 'malformed original_path')
assert.equal(isServerImageRow({ ...webOnly, storage_path: undefined }), false, 'missing storage_path')
assert.equal(isServerImageRow(null), false, 'not an object')

console.log('face-search-rows: ok')
