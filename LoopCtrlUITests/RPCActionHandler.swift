import Foundation

/// The JSON-RPC dispatch surface shared by the XCTest and CoreDevice engines.
protocol RPCActionHandler: AnyObject {
    func dispatch(method: String, params: [String: JSONValue]?) -> ([String: JSONValue]?, JSONRPCError?)
}
