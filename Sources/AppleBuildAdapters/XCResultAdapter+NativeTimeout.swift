extension [TestSummaryJSON.Failure] {
    /// The shortest `durationInSeconds` among these failures, or `nil` when any of them records none: a
    /// duration that is not known for every one of them says nothing about all of them.
    var shortestRecordedDuration: Double? {
        let durations = compactMap(\.durationInSeconds)
        return durations.count == count ? durations.min() : nil
    }
}
