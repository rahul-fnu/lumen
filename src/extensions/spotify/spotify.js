// Only validated Spotify item URIs cross the Apple Events boundary.
function run(argv) {
    if (argv.length !== 1 || !/^spotify:(track|playlist|artist):[A-Za-z0-9]{22}$/.test(argv[0])) {
        throw Error("Expected a Spotify track, playlist, or artist URI.");
    }
    const spotify = Application("com.spotify.client");
    spotify.activate();
    spotify.playTrack(argv[0]);
    return "[]";
}
