#if !canImport(ObjectiveC)
/// Linux stand-in for the Objective-C runtime's `autoreleasepool`. Foundation
/// autoreleases nothing there, so there is nothing to drain.
func autoreleasepool<Result>(invoking body: () throws -> Result) rethrows -> Result {
    try body()
}
#endif
