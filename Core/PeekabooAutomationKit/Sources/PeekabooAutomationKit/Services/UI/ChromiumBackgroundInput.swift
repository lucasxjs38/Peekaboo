import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import PeekabooFoundation

/// Background pointer input for Chromium/Electron windows on macOS.
///
/// Chromium gates pointer and keyboard handling behind the application's AppKit active state.
/// Following the approach CUA's cua-driver documents, this posts an `NSEventTypeAppKitDefined`
/// / application-activated record to just the target process (so its AppKit believes it is
/// active while WindowServer's frontmost process stays as it is), posts the Chromium click
/// recipe to the pid, and then posts the deactivated record again.
enum ChromiumBackgroundInput {
    private typealias PostEventRecordToFn = @convention(c) (
        UnsafePointer<ProcessSerialNumber>, UnsafePointer<UInt8>
    ) -> Int32
    private typealias GetProcessForPIDFn = @convention(c) (
        pid_t, UnsafeMutablePointer<ProcessSerialNumber>
    ) -> Int32
    private typealias SetWindowLocationFn = @convention(c) (UnsafeMutableRawPointer, CGPoint) -> Void
    private typealias SetIntegerFieldFn = @convention(c) (UnsafeMutableRawPointer, UInt32, Int64) -> Void

    nonisolated(unsafe) private static let skyLight = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        RTLD_LAZY)

    private static let postEventRecord: PostEventRecordToFn? = {
        guard let skyLight, let symbol = dlsym(skyLight, "SLPSPostEventRecordTo") else { return nil }
        return unsafeBitCast(symbol, to: PostEventRecordToFn.self)
    }()

    private static let getProcessForPID: GetProcessForPIDFn? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "GetProcessForPID") else { return nil }
        return unsafeBitCast(symbol, to: GetProcessForPIDFn.self)
    }()

    private static let setWindowLocation: SetWindowLocationFn? = {
        guard let skyLight, let symbol = dlsym(skyLight, "CGEventSetWindowLocation") else { return nil }
        return unsafeBitCast(symbol, to: SetWindowLocationFn.self)
    }()

    private static let setIntegerField: SetIntegerFieldFn? = {
        guard let skyLight, let symbol = dlsym(skyLight, "SLEventSetIntegerValueField") else { return nil }
        return unsafeBitCast(symbol, to: SetIntegerFieldFn.self)
    }()

    static var isAvailable: Bool {
        self.postEventRecord != nil && self.getProcessForPID != nil &&
            self.setWindowLocation != nil && self.setIntegerField != nil
    }

    /// Post the AppKit application-activated/-deactivated event record for `windowID` to `pid`.
    /// Posted to one process only: it changes what that app's AppKit believes (`NSApp.isActive`);
    /// WindowServer's front process stays as it is.
    @discardableResult
    static func postAppKitActivation(pid: pid_t, windowID: CGWindowID, activated: Bool) -> Bool {
        guard let postEventRecord, let getProcessForPID else { return false }
        var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
        guard getProcessForPID(pid, &psn) == 0 else { return false }

        // NSEventTypeAppKitDefined (0x0D) record, subtype at 0x8A: 1 activated / 2 deactivated.
        var record = [UInt8](repeating: 0, count: 0xF8)
        record[0x04] = 0xF8
        record[0x08] = 0x0D
        record[0x3C] = UInt8(truncatingIfNeeded: windowID)
        record[0x3D] = UInt8(truncatingIfNeeded: windowID >> 8)
        record[0x3E] = UInt8(truncatingIfNeeded: windowID >> 16)
        record[0x3F] = UInt8(truncatingIfNeeded: windowID >> 24)
        record[0x8A] = activated ? 0x01 : 0x02

        return record.withUnsafeBufferPointer { buffer in
            postEventRecord(&psn, buffer.baseAddress!) == 0
        }
    }

    /// Background left click at a Chromium window point that does not expose a pressable AX
    /// element: briefly let the target app's AppKit believe it is active, post the
    /// Chromium-compatible window-stamped pointer recipe to the pid, and restore the deactivated
    /// state. The WindowServer front process, the pointer and the user's keyboard are untouched.
    static func click(
        at point: CGPoint,
        windowID: CGWindowID,
        windowBounds: CGRect,
        targetProcessIdentifier: pid_t) -> Bool
    {
        guard BackgroundOnlyPolicy.isEnabled, self.isAvailable else { return false }
        guard let setWindowLocation, let setIntegerField else { return false }

        guard self.postAppKitActivation(
            pid: targetProcessIdentifier, windowID: windowID, activated: true)
        else { return false }
        defer {
            _ = self.postAppKitActivation(
                pid: targetProcessIdentifier, windowID: windowID, activated: false)
        }
        usleep(50_000)

        let source = CGEventSource(stateID: .hidSystemState)
        let gesture = Int64(Date().timeIntervalSince1970 * 1_000_000_000)
        let windowPoint = CGPoint(x: point.x - windowBounds.minX, y: point.y - windowBounds.minY)

        func post(
            _ type: CGEventType,
            screen: CGPoint,
            local: CGPoint,
            clickState: Int64,
            phase: Int64)
        {
            guard let event = CGEvent(
                mouseEventSource: source,
                mouseType: type,
                mouseCursorPosition: screen,
                mouseButton: .left)
            else { return }
            let raw = Unmanaged.passUnretained(event).toOpaque()
            setWindowLocation(raw, local)
            for field in [51, 91, 92] {
                setIntegerField(raw, UInt32(field), Int64(windowID))
            }
            setIntegerField(raw, 58, gesture)
            setIntegerField(raw, 1, clickState)
            setIntegerField(raw, 3, 0)
            setIntegerField(raw, 7, 3)
            setIntegerField(raw, 0, phase)
            event.postToPid(targetProcessIdentifier)
        }

        let offScreen = CGPoint(x: -1, y: -1)
        let offScreenLocal = CGPoint(x: -10_000, y: -10_000)
        post(.mouseMoved, screen: point, local: windowPoint, clickState: 0, phase: 2)
        usleep(15_000)
        post(.leftMouseDown, screen: offScreen, local: offScreenLocal, clickState: 1, phase: 1)
        usleep(1_000)
        post(.leftMouseUp, screen: offScreen, local: offScreenLocal, clickState: 1, phase: 2)
        usleep(100_000)
        post(.leftMouseDown, screen: point, local: windowPoint, clickState: 1, phase: 3)
        usleep(1_000)
        post(.leftMouseUp, screen: point, local: windowPoint, clickState: 1, phase: 3)
        usleep(50_000)
        return true
    }
}
