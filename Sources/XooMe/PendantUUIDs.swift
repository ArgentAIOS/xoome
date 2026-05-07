import CoreBluetooth

enum PendantUUIDs {
    static let service = CBUUID(string: "632DE001-604C-446B-A80F-7963E950F3FB")
    static let tx      = CBUUID(string: "632DE002-604C-446B-A80F-7963E950F3FB")
    static let rx      = CBUUID(string: "632DE003-604C-446B-A80F-7963E950F3FB")

    static let batteryService = CBUUID(string: "180F")
    static let batteryLevel   = CBUUID(string: "2A19")

    static let advertisedName = "Pendant"
}
