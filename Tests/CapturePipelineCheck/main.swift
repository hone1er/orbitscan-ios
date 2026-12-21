// SPDX-License-Identifier: MPL-2.0
// Runs the real CapturePipeline on macOS with photos that overlap, finish out of order, or never finish:
//   swiftc Sources/CapturePipeline.swift Tests/CapturePipelineCheck/main.swift -o /tmp/capture-pipeline-check && /tmp/capture-pipeline-check
import Foundation

func check(_ condition: @autoclosure () -> Bool, _ label: String) {
    guard condition() else {
        print("FAILED: \(label)")
        exit(1)
    }
    print("ok: \(label)")
}

/// Results arrive on other queues, so collect them behind a lock.
final class Results {
    private let lock = NSLock()
    private var all: [CapturePipeline<String>.Finished] = []
    func add(_ finished: CapturePipeline<String>.Finished) { lock.withLock { all.append(finished) } }
    var list: [CapturePipeline<String>.Finished] { lock.withLock { all } }
    subscript(shotId: String) -> CapturePipeline<String>.Finished? { list.first { $0.shotId == shotId } }
}

func wait(_ seconds: TimeInterval = 3, until done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if done() { return true }
        usleep(5_000)
    }
    return done()
}

func accept(
    _ pipeline: CapturePipeline<String>, _ id: Int64, shotId: String? = nil, inBracket: Bool = false, into results: Results
) -> String? {
    let result = pipeline.accept(
        photoID: id, shotId: shotId, inBracket: inBracket, snapshot: "press-\(id)", completion: results.add
    )
    return try? result.get()
}

func save(_ pipeline: CapturePipeline<String>, _ id: Int64) {
    pipeline.update(photoID: id) { $0.processedImage = Data("photo-\(id)".utf8) }
    pipeline.finish(photoID: id)
}

// 1. Fast taps: the shutter opens again after the exposure, not after saving
var results = Results()
var pipeline = CapturePipeline<String>()
check(accept(pipeline, 1, into: results) == "shot_001", "the first photo is accepted")
check(pipeline.isShutterBusy, "the shutter is busy while the sensor exposes")
check(accept(pipeline, 2, into: results) == nil, "a tap during the exposure is refused")
pipeline.markExposureComplete(photoID: 99)
check(pipeline.isShutterBusy, "another photo's callback does not open the shutter")
pipeline.markExposureComplete(photoID: 1)
check(!pipeline.isShutterBusy && pipeline.inFlightCount == 1, "the shutter opens while the photo is still saving")
check(accept(pipeline, 3, into: results) == "shot_002", "the refused tap used no number")

// 2. No more than four at once
pipeline.markExposureComplete(photoID: 3)
check(accept(pipeline, 4, into: results) == "shot_003", "third photo")
pipeline.markExposureComplete(photoID: 4)
check(accept(pipeline, 5, into: results) == "shot_004", "fourth photo")
pipeline.markExposureComplete(photoID: 5)
check(pipeline.inFlightCount == 4 && pipeline.isShutterBusy, "four photos in flight keep the shutter busy")
for id in Int64(10)..<15 { check(accept(pipeline, id, into: results) == nil, "a fifth photo is refused") }

// 3. Out-of-order finish keeps each photo with its own name and data
pipeline.update(photoID: 3) { $0.rawImage = Data("raw-3".utf8) }
pipeline.update(photoID: 3) { $0.depthBin = Data("depth-3".utf8); $0.depthMeta = "meta-3" }
for id in [Int64(5), 3, 4, 1] { save(pipeline, id) }
check(results.list.map(\.shotId) == ["shot_004", "shot_002", "shot_003", "shot_001"], "photos may finish in any order")
for (id, shotId) in [(1, "shot_001"), (3, "shot_002"), (4, "shot_003"), (5, "shot_004")] {
    let finished = results[shotId]
    check(
        finished?.parts.processedImage == Data("photo-\(id)".utf8) && finished?.snapshot == "press-\(id)"
            && finished?.problem == nil,
        "\(shotId) kept its own photo"
    )
}
check(results["shot_002"]?.parts.rawImage == Data("raw-3".utf8), "the RAW file stays with its photo")
check(results["shot_002"]?.parts.depthMeta == "meta-3", "the depth map stays with its photo")
check(results["shot_003"]?.parts.depthBin == nil, "and does not reach the next photo")
check(pipeline.inFlightCount == 0 && !pipeline.isShutterBusy, "everything is free again")
save(pipeline, 1)
check(results.list.count == 4, "a photo finishes only once")

// 4. Names: Studio's names do not use the counter, and failed photos never cause a duplicate
check(accept(pipeline, 20, shotId: "pair_7", into: results) == "pair_7", "Studio's name is kept")
save(pipeline, 20)
check(accept(pipeline, 21, into: results) == "shot_005", "Studio's shot used no number")
pipeline.finish(photoID: 21, problem: "failed")
check(results["shot_005"]?.problem == "failed", "a failure is reported")
check(accept(pipeline, 22, into: results) == "shot_005", "the failed photo's number is used again")
pipeline.markExposureComplete(photoID: 22)
check(accept(pipeline, 23, into: results) == "shot_006", "next number")
pipeline.markExposureComplete(photoID: 23)
pipeline.finish(photoID: 22, problem: "failed")
check(accept(pipeline, 24, into: results) == "shot_007", "a number in use is never given out twice")
pipeline.finish(photoID: 24)
save(pipeline, 23)
check(accept(pipeline, 25, into: results) == "shot_007", "a photo that delivered no image frees its number too")
save(pipeline, 25)

// 5. A focus bracket waits for earlier photos, then has the camera to itself
results = Results()
pipeline = CapturePipeline<String>()
var bracketStarted = false
_ = accept(pipeline, 1, into: results)
pipeline.markExposureComplete(photoID: 1)
check(pipeline.reserveForBracket { bracketStarted = true }, "a bracket can be requested while a photo is saving")
check(!bracketStarted, "it waits for that photo")
check(!pipeline.reserveForBracket {}, "a second bracket is refused")
check(accept(pipeline, 2, into: results) == nil, "single photos are refused meanwhile")
save(pipeline, 1)
check(bracketStarted, "it starts once the photo is saved")
check(accept(pipeline, 3, into: results) == nil, "a remote shot cannot land between the planes")
check(accept(pipeline, 4, inBracket: true, into: results) == "shot_002", "the bracket gets one number")
save(pipeline, 4)
check(accept(pipeline, 5, shotId: "shot_002", inBracket: true, into: results) == "shot_002", "its planes share it")
save(pipeline, 5)
pipeline.endBracket()
check(accept(pipeline, 6, inBracket: true, into: results) == nil, "no plane is accepted after the bracket")
check(accept(pipeline, 7, into: results) == "shot_003", "single photos work again")
bracketStarted = false
save(pipeline, 7)
check(!bracketStarted, "a finished bracket does not start again")
check(pipeline.reserveForBracket { bracketStarted = true } && bracketStarted, "an idle camera starts a bracket at once")

// 6. Missing callbacks: the shutter opens, and only the lost photo is given up
results = Results()
pipeline = CapturePipeline<String>(exposureTimeout: 0.1, captureTimeout: 0.6)
_ = accept(pipeline, 1, into: results)
check(wait { !pipeline.isShutterBusy }, "the shutter opens without the exposure callback")
check(pipeline.inFlightCount == 1 && results.list.isEmpty, "the photo itself is still expected")
usleep(200_000)
check(accept(pipeline, 2, into: results) == "shot_002", "another photo can be taken")
pipeline.markExposureComplete(photoID: 2)
check(wait { results["shot_001"] != nil }, "a lost photo is given up")
check(results["shot_001"]?.problem != nil && pipeline.inFlightCount == 1, "only the lost photo is given up")
save(pipeline, 2)
check(results["shot_002"]?.problem == nil, "the other photo is saved")
save(pipeline, 1)
check(results.list.count == 2, "a late answer for a lost photo is ignored")
check(accept(pipeline, 3, into: results) == "shot_003", "numbering goes on")
for _ in 0..<4 {
    usleep(250_000)
    pipeline.noteAnswer(photoID: 3)
}
check(results["shot_003"] == nil, "a slow photo the camera still reports on is not given up")
save(pipeline, 3)
check(results["shot_003"]?.problem == nil, "and it is saved")

// 7. Many queues at once
results = Results()
pipeline = CapturePipeline<String>()
DispatchQueue.concurrentPerform(iterations: 2_000) { index in
    let id = Int64(index)
    guard accept(pipeline, id, into: results) != nil else { return }
    pipeline.markExposureComplete(photoID: id)
    save(pipeline, id)
}
let names: [String] = results.list.map(\.shotId).sorted { (a: String, b: String) -> Bool in
    a.count == b.count ? a < b : a.count < b.count
}
check(pipeline.inFlightCount == 0 && !names.isEmpty, "every accepted photo finished")
// Spelled out in steps: older compilers give up on this as one expression.
let expectedNames: [String] = results.list.indices.map { (index: Int) -> String in
    String(format: "shot_%03d", index + 1)
}
check(names == expectedNames, "no number is skipped or used twice")

// 8. onExposed fires once on exposure completion, BEFORE finish, and never twice
results = Results()
pipeline = CapturePipeline<String>()
var exposedEvents: [String] = []
let acceptExp = pipeline.accept(
    photoID: 77,
    shotId: "auto_r1_001",
    snapshot: "press-77",
    onExposed: { exposedEvents.append(results.list.isEmpty ? "before_finish" : "after_finish") },
    completion: results.add
)
check((try? acceptExp.get()) == "auto_r1_001", "exposed test photo accepted")
pipeline.markExposureComplete(photoID: 77)
pipeline.markExposureComplete(photoID: 77)
check(exposedEvents == ["before_finish"], "onExposed fires exactly once before finish")
save(pipeline, 77)
check(exposedEvents == ["before_finish"], "onExposed never fires again on finish")

print("All capture pipeline checks passed")
