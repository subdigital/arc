import ArcApp

// The app itself lives in the package's ArcApp module, so `swift test` covers it without launching Arc.
await ArcAppEntryPoint.main()
