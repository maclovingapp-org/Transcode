#!/usr/bin/env swift
// Thin wrapper so `swift Scripts/generate_fixtures.swift [dir]` works too.
// The generator itself lives in TranscodeCore/Sources/TranscodeFixtures (shared with the tests).
import Foundation

let script = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("generate_fixtures.sh")
let task = Process()
task.executableURL = URL(fileURLWithPath: "/bin/bash")
task.arguments = [script.path] + CommandLine.arguments.dropFirst()
try task.run()
task.waitUntilExit()
exit(task.terminationStatus)
