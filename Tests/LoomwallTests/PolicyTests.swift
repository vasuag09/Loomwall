import CoreGraphics
import Foundation
import Testing
@testable import Loomwall

@Suite("Pause policy")
struct PlaybackPolicyTests {
    typealias I = PlaybackPolicy.Inputs

    @Test func playsWhenNothingApplies() {
        #expect(PlaybackPolicy.reasons(I()).isEmpty)
    }

    @Test func batteryOnlyPausesWhenSettingIsOn() {
        #expect(PlaybackPolicy.reasons(I(pauseOnBattery: true, onBattery: true)) == [.battery])
        #expect(PlaybackPolicy.reasons(I(pauseOnBattery: false, onBattery: true)).isEmpty)
        #expect(PlaybackPolicy.reasons(I(pauseOnBattery: true, onBattery: false)).isEmpty)
    }

    @Test func coveredOnlyPausesWhenSettingIsOn() {
        #expect(PlaybackPolicy.reasons(I(pauseWhenCovered: true, covered: true)) == [.covered])
        #expect(PlaybackPolicy.reasons(I(pauseWhenCovered: false, covered: true)).isEmpty)
    }

    @Test func systemStatesAlwaysPause() {
        #expect(PlaybackPolicy.reasons(I(lowPowerMode: true)) == [.lowPower])
        #expect(PlaybackPolicy.reasons(I(asleep: true)) == [.asleep])
        #expect(PlaybackPolicy.reasons(I(locked: true)) == [.locked])
        #expect(PlaybackPolicy.reasons(I(userPaused: true)) == [.user])
    }

    @Test func reasonsCombine() {
        let all = I(userPaused: true, pauseOnBattery: true, onBattery: true, lowPowerMode: true,
                    pauseWhenCovered: true, covered: true, asleep: true, locked: true)
        #expect(PlaybackPolicy.reasons(all) == Set(PauseReason.allCases))
    }
}

@Suite("Window coverage")
struct CoverageTests {
    let screen = CGRect(x: 0, y: 33, width: 1512, height: 900) // usable area, Quartz coords

    @Test func noWindowsMeansZero() {
        #expect(Coverage.fraction(of: screen, coveredBy: []) == 0)
    }

    @Test func maximisedWindowCountsAsCovered() {
        // A "zoomed" window fills the usable area exactly: must pass the threshold.
        let f = Coverage.fraction(of: screen, coveredBy: [screen])
        #expect(f == 1)
        #expect(f >= Coverage.threshold)
    }

    @Test func halfScreenWindowIsNotCovered() {
        let left = CGRect(x: 0, y: 33, width: 756, height: 900)
        let f = Coverage.fraction(of: screen, coveredBy: [left])
        #expect(abs(f - 0.5) < 0.03)
        #expect(f < Coverage.threshold)
    }

    @Test func twoSplitViewWindowsTogetherCover() {
        let left = CGRect(x: 0, y: 33, width: 756, height: 900)
        let right = CGRect(x: 756, y: 33, width: 756, height: 900)
        #expect(Coverage.fraction(of: screen, coveredBy: [left, right]) >= Coverage.threshold)
    }

    @Test func slightlySmallerWindowLeavesWallpaperVisible() {
        // A big window with a visible margin of desktop around it should keep playing.
        let inset = screen.insetBy(dx: 60, dy: 40)
        #expect(Coverage.fraction(of: screen, coveredBy: [inset]) < Coverage.threshold)
    }

    @Test func windowsOnOtherDisplaysAreIgnored() {
        let otherDisplay = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
        #expect(Coverage.fraction(of: screen, coveredBy: [otherDisplay]) == 0)
    }
}

@Suite("Settings")
final class SettingsTests {
    private var domains: [String] = []

    func fresh() -> (Settings, UserDefaults) {
        let name = "loomwall-tests-\(UUID().uuidString)"
        domains.append(name)
        let defaults = UserDefaults(suiteName: name)!
        return (Settings(defaults: defaults), defaults)
    }

    deinit {
        for name in domains { UserDefaults.standard.removePersistentDomain(forName: name) }
    }

    @Test func defaults() {
        let (s, _) = fresh()
        #expect(s.isMuted)
        #expect(s.pauseOnBattery)
        #expect(s.pauseWhenCovered)
        #expect(s.matchDesktopPicture)
        #expect(!s.userPaused)
        #expect(s.fillMode == .fill)
    }

    /// Regression: `-pauseOnBattery NO` on the command line arrives as the
    /// STRING "NO". It used to be ignored (treated as unset → default true).
    @Test func stringOverridesAreHonoured() {
        let (s, d) = fresh()
        d.set("NO", forKey: "pauseOnBattery")
        d.set("NO", forKey: "matchDesktopPicture")
        d.set("YES", forKey: "userPaused")
        #expect(!s.pauseOnBattery)
        #expect(!s.matchDesktopPicture)
        #expect(s.userPaused)
    }

    @Test func roundTrip() {
        let (s, _) = fresh()
        s.pauseOnBattery = false
        s.fillMode = .fit
        #expect(!s.pauseOnBattery)
        #expect(s.fillMode == .fit)
    }
}

@Suite("Naming")
struct NamingTests {
    @Test func optimizedNamesNeverStackSuffixes() {
        let u: (String) -> URL = { URL(fileURLWithPath: "/x/\($0)") }
        #expect(AppDelegate.baseName(u("Clip.mp4")) == "Clip")
        #expect(AppDelegate.baseName(u("Clip-3024px.mp4")) == "Clip")
        #expect(AppDelegate.baseName(u("Clip-3024px-3024px.mp4")) == "Clip")
        #expect(AppDelegate.baseName(u("Villain_Arc_Live_Wallpaper_4K-1920px.mp4")) == "Villain_Arc_Live_Wallpaper_4K")
        #expect(AppDelegate.baseName(u("Trip-2024.mov")) == "Trip-2024") // years aren't sizes
    }
}

@Suite("Desktop picture")
struct DesktopPictureTests {
    /// Regression: matching the desktop picture replaced the user's Aerial
    /// selection, which turned the lock-screen video off.
    @Test func neverOverridesAnInstalledAerial() {
        #expect(StillFrame.shouldApply(matchSetting: true, aerialActive: false))
        #expect(!StillFrame.shouldApply(matchSetting: true, aerialActive: true))
        #expect(!StillFrame.shouldApply(matchSetting: false, aerialActive: false))
    }
}
