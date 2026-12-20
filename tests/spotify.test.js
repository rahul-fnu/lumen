const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const script = fs.readFileSync(`${__dirname}/../src/extensions/spotify/spotify.js`, "utf8");

test("only explicit Spotify track, playlist and artist URIs reach the player", () => {
    const played = [];
    let activations = 0;
    const player = {
        running: () => true,
        activate: () => ++activations,
        playerState: () => "paused",
        playTrack: uri => played.push(uri),
    };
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

test("a cold start waits for the process and Apple Events, then plays once", () => {
    const uri = "spotify:track:0123456789abcdefghijkl";
    const played = [];
    let activated = false;
    let elapsed = 0;
    const player = {
        activate() { activated = true; },
        running: () => activated && elapsed >= 0.2,
        playerState() {
            if (elapsed < 0.4) throw Object.assign(Error("Not ready"), { errorNumber: -609 });
            return "stopped";
        },
        playTrack(value) { played.push(value); },
    };
    const context = vm.createContext({ Application: () => player, delay: seconds => { elapsed += seconds; } });
    vm.runInContext(script, context);
    context.run([uri]);
    assert.ok(elapsed >= 0.4);
    assert.deepEqual(played, [uri]);
});

test("a stalled launch times out and Automation denials are not retried", () => {
    const uri = "spotify:playlist:0123456789abcdefghijkl";
    let waits = 0;
    const player = { activate() {}, running: () => false, playTrack: () => assert.fail("unexpected playback") };
    const context = vm.createContext({ Application: () => player, delay: () => ++waits });
    vm.runInContext(script, context);
    assert.throws(() => context.run([uri]), /did not finish starting/);
    assert.ok(waits > 0 && waits <= 50);
    waits = 0;
    player.running = () => true;
    player.playerState = () => { throw Object.assign(Error("Denied"), { errorNumber: -1743 }); };
    assert.throws(() => context.run([uri]), /Denied/);
    assert.equal(waits, 0);
});
