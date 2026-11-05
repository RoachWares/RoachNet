import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class OrgRunProcesses {
    private let leader: pid_t
    private let lock = NSLock()
    private var known: [pid_t: UInt64] = [:]
    private var groupGone = false
    private var lastLook = Date.distantPast
    private let interval: TimeInterval

    init(leader: pid_t, interval: TimeInterval = 0.5) {
        self.leader = leader
        self.interval = interval
        look()
    }

    func watch() {
        lock.lock()
        let due = Date().timeIntervalSince(lastLook) >= interval
        lock.unlock()
        if due { look() }
    }

    func end(grace: TimeInterval) {
        signal(SIGTERM)
        let deadline = Date().addingTimeInterval(grace)
        repeat {
            if look().isEmpty { return }
            usleep(50_000)
        } while Date() < deadline
        signal(SIGKILL)
    }

    @discardableResult
    private func look() -> [pid_t] {
        let rows = OrgProcessTable.rows()
        let me = getpid()
        lock.lock()
        defer { lock.unlock() }
        lastLook = Date()
        var children: [pid_t: [OrgProcessTable.Row]] = [:]
        for row in rows { children[row.ppid, default: []].append(row) }
        var living: [pid_t] = []
        var seen = Set<pid_t>()
        func keep(_ row: OrgProcessTable.Row) {
            guard row.pid != me, seen.insert(row.pid).inserted else { return }
            if known[row.pid] == nil { known[row.pid] = row.start }
            if !row.zombie { living.append(row.pid) }
        }
        var groupSeen = false
        for row in rows {
            if row.pid == leader {
                if let start = known[leader], start != row.start { continue }
                groupSeen = true
                keep(row)
            } else if !groupGone && row.pgid == leader {
                groupSeen = true
                keep(row)
            } else if let start = known[row.pid], start == row.start {
                keep(row)
            }
        }
        if !groupSeen { groupGone = true }
        var frontier = Array(seen)
        while let parent = frontier.popLast() {
            for child in children[parent] ?? [] where !seen.contains(child.pid) {
                keep(child)
                frontier.append(child.pid)
            }
        }
        return living
    }

    private func signal(_ number: Int32) {
        let living = look()
        lock.lock()
        let group = groupGone ? nil : leader
        lock.unlock()
        if let group, group > 1, group != getpgrp() { killpg(group, number) }
        for pid in living where pid > 1 { kill(pid, number) }
    }
}

enum OrgProcessTable {
    struct Row {
        let pid: pid_t
        let ppid: pid_t
        let pgid: pid_t
        let start: UInt64
        let zombie: Bool
    }

    #if canImport(Darwin)
    static func rows() -> [Row] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        size += 32 * stride
        var processes = [kinfo_proc](repeating: kinfo_proc(), count: size / stride)
        guard sysctl(&mib, u_int(mib.count), &processes, &size, nil, 0) == 0 else { return [] }
        return processes.prefix(size / stride).map { info in
            let started = info.kp_proc.p_un.__p_starttime
            return Row(
                pid: info.kp_proc.p_pid, ppid: info.kp_eproc.e_ppid, pgid: info.kp_eproc.e_pgid,
                start: UInt64(max(started.tv_sec, 0)) &* 1_000_000 &+ UInt64(max(Int(started.tv_usec), 0)),
                zombie: Int32(info.kp_proc.p_stat) == SZOMB)
        }
    }
    #else
    static func rows() -> [Row] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return [] }
        var rows: [Row] = []
        for name in names {
            guard let pid = pid_t(name),
                let stat = try? String(contentsOfFile: "/proc/\(name)/stat", encoding: .utf8),
                let close = stat.lastIndex(of: ")")
            else { continue }
            let fields = stat[stat.index(after: close)...].split(separator: " ")
            guard fields.count > 19, let ppid = pid_t(fields[1]), let pgid = pid_t(fields[2]),
                let start = UInt64(fields[19])
            else { continue }
            rows.append(Row(pid: pid, ppid: ppid, pgid: pgid, start: start, zombie: fields[0] == "Z"))
        }
        return rows
    }
    #endif
}
