const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const script = fs.readFileSync(`${__dirname}/../src/extensions/spotify/spotify.js`, "utf8");

test("only explicit Spotify track, playlist and artist URIs reach the player", () => {
    const played = [];
    let activations = 0;
    const player = { running: () => true, activate: () => ++activations, playTrack: uri => played.push(uri) };
    const context = vm.createContext({ Application: () => player });
    vm.runInContext(script, context);
    const id = "0123456789abcdefghijkl";
    const items = ["track", "playlist", "artist"].map(type => `spotify:${type}:${id}`);
    for (const uri of items) context.run([uri]);
    for (const value of ["search text", `spotify:episode:${id}`, `spotify:track:${id}/extra`, "spotify:artist:"]) {
        assert.throws(() => context.run([value]), /Expected a Spotify/);
    }
    assert.deepEqual(played, items);
    assert.equal(activations, items.length);
});
