// Tests for the hand-written QR encoder in
// server/Sources/App/Resources/web-ui-qr.js (byte mode, error
// correction level M). The expected matrices were cross-checked
// against an independent QR implementation (python-qrcode, same mode
// and level, mask forced to the one this encoder's penalty scoring
// picks), so a mistake in error correction, masking or module
// placement fails here instead of only showing up as an unscannable
// code. Run with: node --test tools/web-ui-qr-test/qr.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import vm from "node:vm";

const source = readFileSync(
  new URL("../../server/Sources/App/Resources/web-ui-qr.js", import.meta.url),
  "utf8"
);
const context = vm.createContext({ TextEncoder });
vm.runInContext(source, context);
const { qrMatrix } = context;

function render(text) {
  const matrix = qrMatrix(text);
  assert.notEqual(matrix, null, `no QR matrix for ${text}`);
  return Array.from(matrix, (row) => Array.from(row, (dark) => (dark ? "#" : ".")).join(""));
}

test("qrMatrix HELLO", () => {
  assert.deepEqual(render("HELLO"), [
    "#######.##.#..#######",
    "#.....#..##.#.#.....#",
    "#.###.#..####.#.###.#",
    "#.###.#.#..#..#.###.#",
    "#.###.#.#...#.#.###.#",
    "#.....#.#.##..#.....#",
    "#######.#.#.#.#######",
    "........#####........",
    "#...#.######.#####..#",
    "...###..#.###..#.####",
    "#.##..#.#.##..###..#.",
    "###..#...#...##.#....",
    "..#.###..#..###...##.",
    "........###.###..#.##",
    "#######.##..##...#.#.",
    "#.....#....##..#...#.",
    "#.###.#.#..#..###.#.#",
    "#.###.#....##....#.##",
    "#.###.#..###..####...",
    "#.....#..#...##......",
    "#######.#...#####.#.#",
  ]);
});

test("qrMatrix URL", () => {
  assert.deepEqual(render("https://example.com/d/abc123"), [
    "#######..#.#####..###.#######",
    "#.....#....######.#.#.#.....#",
    "#.###.#.#....#.#...##.#.###.#",
    "#.###.#.##.##.##.#.#..#.###.#",
    "#.###.#.#..##..##.##..#.###.#",
    "#.....#.#...#....##...#.....#",
    "#######.#.#.#.#.#.#.#.#######",
    "........##.##.#.#.#.#........",
    "#.#####..#..#...##....#####..",
    "#.####.##...####..###.###...#",
    ".######.##.#.######.##.##....",
    "#.###..#..##.#.#...###.#.#.#.",
    ".#....#.#.#.#.##.###.....##..",
    "#..##...##.#...##..#.####...#",
    ".###.##.##........#.#.#####..",
    ".#.#.#.######.#.#...##..#..#.",
    ".#..#.###.#.#...####.....##..",
    "####...##..#####...######.#.#",
    "#..####..##.#######.#...#.#..",
    "#..#........##.#..###......#.",
    "#.##.##.##.##.##.########.###",
    "........#.#.#..##...#...#####",
    "#######..##.#....####.#.###..",
    "#.....#.##.#..#.#..##...#..#.",
    "#.###.#.#####...#.#.#####.#.#",
    "#.###.#.##.#####.#####.#.##..",
    "#.###.#.###.#.####...#######.",
    "#.....#..#.##.##.##.#.####.#.",
    "#######.#...##.#...#.####.#..",
  ]);
});

test("qrMatrix returns null beyond version 10 capacity", () => {
  assert.equal(qrMatrix("x".repeat(300)), null);
});
