// Only validated Spotify item URIs cross the Apple Events boundary.
function run(argv) {
    if (argv.length !== 1 || !/^spotify:(track|playlist|artist):[A-Za-z0-9]{22}$/.test(argv[0])) {
        throw Error("Expected a Spotify track, playlist, or artist URI.");
    }
    const spotify = Application("com.spotify.client");
    spotify.activate();
    // A process can be running before it accepts Apple Events. Probe before
    // sending playback so a slow launch never causes duplicate play requests.
    for (let attempt = 0; attempt <= 50; ++attempt) {
        if (attempt) delay(0.1);
        if (!spotify.running()) continue;
        try {
            spotify.playerState();
        } catch (error) {
            if (error.errorNumber !== -600 && error.errorNumber !== -609) throw error;
            continue;
        }
        spotify.playTrack(argv[0]);
        return "[]";
    }
    throw Error("Spotify did not finish starting. Check that you are signed in.");
}
