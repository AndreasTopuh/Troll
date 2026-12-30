//
//  TrollFastCommandTests.swift
//  leanring-buddyTests
//
//  TrollFastCommand (Agent/TrollAgentLogic.swift): which requests run at once
//  without a model step, and which must still go to the agent. Runs without
//  Xcode too: scripts/dev/run_fast_command_tests.sh
//

import Foundation
import Testing
@testable import leanring_buddy

struct TrollFastCommandTests {
    @Test func openingAnAppIsFastInEnglishAndIndonesian() {
        #expect(TrollFastCommand.parse("open WhatsApp") == .openApp(applicationName: "WhatsApp"))
        #expect(TrollFastCommand.parse("Buka WhatsApp") == .openApp(applicationName: "WhatsApp"))
        #expect(TrollFastCommand.parse("bukain Safari dong") == .openApp(applicationName: "Safari"))
        #expect(TrollFastCommand.parse("Launch the Notes app.") == .openApp(applicationName: "Notes"))
        // How Gemini Live phrases do_task.
        #expect(TrollFastCommand.parse("Open the WhatsApp application on the Mac.") == .openApp(applicationName: "WhatsApp"))
        #expect(TrollFastCommand.parse("hi Troll, could you open Visual Studio Code please") == .openApp(applicationName: "Visual Studio Code"))
        #expect(TrollFastCommand.parse("tolong buka aplikasi Pulse") == .openApp(applicationName: "Pulse"))
    }

    @Test func quittingAnAppIsFast() {
        #expect(TrollFastCommand.parse("tutup Pulse") == .quitApp(applicationName: "Pulse"))
        #expect(TrollFastCommand.parse("Quit Safari") == .quitApp(applicationName: "Safari"))
        #expect(TrollFastCommand.parse("close the Pulse app") == .quitApp(applicationName: "Pulse"))
        #expect(TrollFastCommand.parse("keluar dari WhatsApp") == .quitApp(applicationName: "WhatsApp"))
    }

    @Test func volumeAndMusicKeysAreFast() {
        #expect(TrollFastCommand.parse("volume 30") == .setVolume(percent: 30))
        #expect(TrollFastCommand.parse("set volume to 75%") == .setVolume(percent: 75))
        #expect(TrollFastCommand.parse("volume ke 250") == .setVolume(percent: 100))
        #expect(TrollFastCommand.parse("volume up") == .mediaKey(action: "volume_up", times: 2))
        #expect(TrollFastCommand.parse("kecilkan suara") == .mediaKey(action: "volume_down", times: 2))
        #expect(TrollFastCommand.parse("mute") == .mediaKey(action: "mute", times: 1))
        #expect(TrollFastCommand.parse("pause the music") == .mediaKey(action: "play_pause", times: 1))
        #expect(TrollFastCommand.parse("putar lagu") == .mediaKey(action: "play_pause", times: 1))
        #expect(TrollFastCommand.parse("next song") == .mediaKey(action: "next", times: 1))
        #expect(TrollFastCommand.parse("lagu sebelumnya") == .mediaKey(action: "previous", times: 1))
    }

    @Test func compoundRequestsGoToTheAgent() {
        #expect(TrollFastCommand.parse("open WhatsApp and send Labu a message") == nil)
        #expect(TrollFastCommand.parse("buka WhatsApp lalu chat Labu") == nil)
        #expect(TrollFastCommand.parse("open Safari, then search cats") == nil)
        #expect(TrollFastCommand.parse("buka Safari terus cari kucing") == nil)
        #expect(TrollFastCommand.parse("tutup Pulse kalau tidak dipakai") == nil)
        // Short enough to look like a three-word app name — only the
        // connector shows it is two things.
        #expect(TrollFastCommand.parse("open Safari and Notes") == nil)
        #expect(TrollFastCommand.parse("buka Safari lalu Notes") == nil)
        #expect(TrollFastCommand.parse("tutup Safari terus Notes") == nil)
    }

    @Test func thingsThatAreNotAnAppGoToTheAgent() {
        #expect(TrollFastCommand.parse("open the file report.pdf") == nil)
        #expect(TrollFastCommand.parse("close this tab") == nil)
        #expect(TrollFastCommand.parse("tutup jendela ini") == nil)
        #expect(TrollFastCommand.parse("open youtube.com") == nil)
        #expect(TrollFastCommand.parse("buka kamera") == nil)
        #expect(TrollFastCommand.parse("open a new window") == nil)
        #expect(TrollFastCommand.parse("open notes from yesterday in Notes") == nil)
        #expect(TrollFastCommand.parse("play lo-fi music on YouTube") == nil)
        // App names have at most three words.
        #expect(TrollFastCommand.parse("buka Safari Notes Mail Music") == nil)
        // The longest real phrasing still works.
        #expect(TrollFastCommand.parse("open the application Visual Studio Code app") == .openApp(applicationName: "Visual Studio Code"))
    }

    @Test func troubleWordsAreNeverFast() {
        // "stop" stops Troll itself; questions and chat are not commands.
        #expect(TrollFastCommand.parse("stop") == nil)
        #expect(TrollFastCommand.parse("what time is it") == nil)
        #expect(TrollFastCommand.parse("how am I doing") == nil)
        #expect(TrollFastCommand.parse("") == nil)
        #expect(TrollFastCommand.parse("   ") == nil)
    }
}
