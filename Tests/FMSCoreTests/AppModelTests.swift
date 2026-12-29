import Foundation
import Testing
@testable import FMS
@testable import FMSCore

@MainActor
private func modelWithShop() async throws -> (AppModel, URL) {
    let home = try makeTempFolder()
    for name in ["Shop", "Shop copy"] {
        for file in ["package.json", "a.js", "b.js"] { try write(file, to: "Code/\(name)/\(file)", in: home) }
    }
    try write("edited", to: "Code/Shop copy/a.js", in: home)
    let model = AppModel(testHome: home)
    await model.start()
    await model.finishOnboarding()
    return (model, home)
}

@MainActor @Test func findsCopiesAndTracksThemThroughActions() async throws {
    let (model, home) = try await modelWithShop()
    defer { try? FileManager.default.removeItem(at: home) }
    #expect(model.problem == nil)
    let project = try #require(model.projects.first)
    #expect(model.projects.count == 1 && project.copies.count == 2)
    let shop = try #require(project.copies.first { $0.name == "Shop" })
    let copy = try #require(project.copies.first { $0.name == "Shop copy" })
    #expect(model.snapshots[shop.id]?.count == 1)

    await model.pin(shop.id, in: project.id)
    #expect(model.copy(shop.id)?.status == .current)
    #expect(try await model.compare(shop, with: copy).changes.map(\.path) == ["a.js"])

    try write("changed again", to: "Code/Shop/b.js", in: home)
    #expect(await model.snapshotNow(shop.id, note: "Before launch"))
    let latest = try #require(model.snapshots[shop.id]?.first)
    let changes = try await model.changes(in: latest)
    #expect(changes.changes.map(\.path) == ["b.js"] && latest.note == "Before launch")
    #expect(try await model.lines(for: changes.changes[0], in: changes)?.contains { $0.kind == .added && $0.text == "changed again" } == true)

    let renamed = try #require(await model.rename(shop.url, to: "Store"))
    #expect(model.copy(shop.id)?.url.path == renamed.path)
    await model.archive(copy.url)
    #expect(model.copy(copy.id)?.status == .archived)
    // Moving it out by hand must clear "Archived" as well, and undoing that must bring it back.
    try FileManager.default.createDirectory(at: home.appendingPathComponent("Elsewhere"), withIntermediateDirectories: true)
    let archiving = try #require(model.operations.first)
    await model.move(try #require(model.copy(copy.id)?.url), into: home.appendingPathComponent("Elsewhere"))
    #expect(model.copy(copy.id)?.status != .archived)
    await model.undo(try #require(model.operations.first))
    #expect(model.copy(copy.id)?.status == .archived)
    await model.undo(archiving)
    #expect(model.copy(copy.id)?.url.path == copy.url.path && model.copy(copy.id)?.status != .archived)
    #expect(model.problem == nil)
}

@MainActor @Test func historySurvivesAFinderRenameAndARelaunch() async throws {
    let (first, home) = try await modelWithShop()
    defer { try? FileManager.default.removeItem(at: home) }
    let shop = try #require(first.projects.first?.copies.first { $0.name == "Shop" })
    try FileManager.default.moveItem(at: shop.url, to: home.appendingPathComponent("Code/Bakery"))
    let second = AppModel(testHome: home)
    await second.start()
    #expect(second.copy(shop.id)?.name == "Bakery")
    #expect(second.projects.count == 1 && second.snapshots[shop.id]?.count == 1)
    let id = try #require(second.projects.first?.id)
    await second.split(shop.id)
    await second.rescan()
    #expect(second.projects.count == 2)
    await second.merge(try #require(second.project(containing: shop.id)?.id), into: id)
    await second.rescan()
    #expect(second.projects.count == 1 && second.problem == nil)
}

@MainActor @Test func startCanBeTriedAgainAfterAFailure() async throws {
    let home = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: home) }
    try write("not a database, but long enough to be read as one", to: "Library/Application Support/FMS/fms.sqlite", in: home)
    let model = AppModel(testHome: home)
    await model.start()
    #expect(model.startProblem != nil && !model.isReady)
    try FileManager.default.removeItem(at: home.appendingPathComponent("Library/Application Support/FMS/fms.sqlite"))
    await model.start()
    #expect(model.startProblem == nil && model.problem == nil && model.isReady)
}
