import Starscream
import Foundation

public protocol ScaledroneDelegate: class {
    func scaledroneDidConnect(scaledrone: Scaledrone, error: Error?)
    func scaledroneDidReceiveError(scaledrone: Scaledrone, error: Error?)
    func scaledroneDidDisconnect(scaledrone: Scaledrone, error: Error?)
}

public protocol ScaledroneAuthenticateDelegate: class {
    func scaledroneDidAuthenticate(scaledrone: Scaledrone, error: Error?)
}

public protocol ScaledroneRoomDelegate: class {
    func scaledroneRoomDidConnect(room: ScaledroneRoom, error: Error?)
    func scaledroneRoomDidReceiveMessage(room: ScaledroneRoom, message: ScaledroneMessage)
}

public protocol ScaledroneObservableRoomDelegate: class {
    func scaledroneObservableRoomDidConnect(room: ScaledroneRoom, members: [ScaledroneMember])
    func scaledroneObservableRoomMemberDidJoin(room: ScaledroneRoom, member: ScaledroneMember)
    func scaledroneObservableRoomMemberDidLeave(room: ScaledroneRoom, member: ScaledroneMember)
}

public class Scaledrone: WebSocketDelegate {
    
    private typealias Callback = ([String:Any]) -> Void
    
    private let socket: WebSocket
    private var callbacks: [Int: Callback] = [:]
    private var callbackId: Int = 0
    private var rooms: [String: ScaledroneRoom] = [:]
    private let channelID: String
    private var data: Any?
    public var clientID: String = ""
    
    private typealias RoomName = String
    private var nextHistoryIndex: [RoomName: Int] = [:]
    private var pendingHistoryMessages: [RoomName: [[String: Any]]] = [:]
    
    public weak var delegate: ScaledroneDelegate?
    public weak var authenticateDelegate: ScaledroneAuthenticateDelegate?
    
    public init(channelID: String, url: String? = "wss://api.scaledrone.com/v3/websocket", data: Any?) {
        self.channelID = channelID
        self.data = data
        socket = WebSocket(url: URL(string: url!)!)
    }
    
    private func createCallback(fn: @escaping Callback) -> Int {
        callbackId += 1
        callbacks[callbackId] = fn
        return callbackId
    }
    
    public func connect() {
        socket.delegate = self
        socket.connect()
    }
    
    public func authenticate(jwt: String) {
        let msg = [
            "type": "authenticate",
            "token": jwt,
            "callback": createCallback(fn: { data in
                self.authenticateDelegate?.scaledroneDidAuthenticate(scaledrone: self, error: data["error"] as? NSError)
            })
            ] as [String : Any]
        self.send(msg)
    }
    
    public func publish(message: Any, room: String) {
        let msg = [
            "type": "publish",
            "room": room,
            "message": message,
            ] as [String : Any]
        self.send(msg)
    }
    
    // MARK: Websocket Delegate Methods.
    
    public func websocketDidConnect(socket: WebSocketClient) {
        var msg = [
            "type": "handshake",
            "channel": self.channelID,
            "callback": createCallback(fn: { data in
                if let clientID = data["client_id"] as? String {
                    self.clientID = clientID
                    self.delegate?.scaledroneDidConnect(scaledrone: self, error: data["error"] as? NSError)
                } else {
                    self.delegate?.scaledroneDidReceiveError(scaledrone: self, error: data["error"] as? NSError)
                }
            })
            ] as [String : Any]
        if (self.data != nil) {
            msg["client_data"] = self.data
        }
        self.send(msg)
    }
    
    public func websocketDidDisconnect(socket: WebSocketClient, error: Error?) {
        delegate?.scaledroneDidDisconnect(scaledrone: self, error: error)
    }
    
    public func websocketDidReceiveMessage(socket: WebSocketClient, text: String) {
        var dic = convertJSONMessageToDictionary(text: text)
        
        if let error = dic["error"] as? String {
            dic["error"] = NSError(domain: "scaledrone.com", code: 0, userInfo: ["error": error])
        }
        
        if let cb = dic["callback"] as? Int {
            if let fn = callbacks[cb] {
                fn(dic)
            }
            return
        }
        
        if let error = dic["error"] as? NSError {
            delegate?.scaledroneDidReceiveError(scaledrone: self, error: error)
            return
        }
        
        
        if let type = dic["type"] as? String {
            if let roomName = dic["room"] as? String {
                if let room = rooms[roomName] as ScaledroneRoom? {
                    switch type {
                    case "publish":
                        delegatePublishMessage(room: room, messageDic: dic)
                    case "observable_members":
                        let members = convertAnyToMembers(any: dic["data"])
                        room.members = members
                        room.observableDelegate?.scaledroneObservableRoomDidConnect(room: room, members: members)
                    case "observable_member_join":
                        let member = convertAnyToMember(any: dic["data"])
                        room.members.append(member)
                        room.observableDelegate?.scaledroneObservableRoomMemberDidJoin(room: room, member: member)
                    case "observable_member_leave":
                        let member = convertAnyToMember(any: dic["data"])
                        room.members = room.members.filter { $0.id != member.id }
                        room.observableDelegate?.scaledroneObservableRoomMemberDidLeave(room: room, member: member)
                    case "history_message":
                        handleHistoryMessage(room: room, messageDic: dic)
                    default: break
                    }
                }
            }
        }
    }
    
    /// Notifies the delegate of new message history type messages in their correct order.
    private func handleHistoryMessage(room: ScaledroneRoom, messageDic: [String: Any]) {
        guard pendingHistoryMessages[room.name] != nil &&
            nextHistoryIndex[room.name] != nil else {
                return
        }
        
        pendingHistoryMessages[room.name]?.append(messageDic)
        
        func findPendingMessage(withIndex index: Int)->  Int? {
            let pendingMessages = pendingHistoryMessages[room.name]!
            return pendingMessages.firstIndex(where: { messageDic in
                messageDic["index"] as? Int == index
            })
        }
        
        while let pendingIndex = findPendingMessage(withIndex: nextHistoryIndex[room.name]!) {
            nextHistoryIndex[room.name]! += 1
            let pending = pendingHistoryMessages[room.name]!.remove(at: pendingIndex)
            delegatePublishMessage(room: room, messageDic: pending)
        }
    }
    
    /// Notifies the delegate of a newly arrived publish type message.
    private func delegatePublishMessage(room: ScaledroneRoom, messageDic: [String: Any]) {
        var member: ScaledroneMember?
        if let clientID = messageDic["client_id"] as? String {
            member = room.members.first(where: { $0.id == clientID })
        }
        
        var time: Date?
        if let timestamp = messageDic["timestamp"] as? Int {
            time = Date(timeIntervalSince1970: TimeInterval(timestamp))
        }
        
        let message = ScaledroneMessage(
            data: messageDic["message"] as Any,
            memberID: messageDic["client_id"] as? String,
            time: time,
            member: member,
            messageID: messageDic["id"] as? String)
        
        room.delegate?.scaledroneRoomDidReceiveMessage(room: room, message: message)
    }
    
    public func websocketDidReceiveData(socket: WebSocketClient, data: Data) {
        print("Should not have received any data: \(data.count)")
    }
    
    private func send(_ value: Any) {
        guard JSONSerialization.isValidJSONObject(value) else {
            print("[WEBSOCKET] Value is not a valid JSON object.\n \(value)")
            return
        }
        
        do {
            let data = try JSONSerialization.data(withJSONObject: value, options: [])
            socket.write(data: data)
        } catch let error {
            print("[WEBSOCKET] Error serializing JSON:\n\(error)")
        }
    }
    
    public func subscribe(roomName: String, messageHistory: Int = 0) -> ScaledroneRoom {
        let room = ScaledroneRoom(name: roomName, scaledrone: self)
        rooms[roomName] = room
        
        let msg = [
            "type": "subscribe",
            "room": roomName,
            "callback": createCallback(fn: { data in
                room.delegate?.scaledroneRoomDidConnect(room: room, error: nil)
            }),
            "history_count": messageHistory,
            "history": messageHistory
            ] as [String : Any]
        self.send(msg)
        
        if messageHistory > 0 {
            nextHistoryIndex[room.name] = 0
            pendingHistoryMessages[room.name] = []
        }
        
        return room
    }
    
    public func disconnect() {
        socket.disconnect()
    }
    
}

public class ScaledroneRoom {
    
    public let name: String
    public let scaledrone: Scaledrone
    public var members: [ScaledroneMember]
    
    public weak var delegate: ScaledroneRoomDelegate?
    public weak var observableDelegate: ScaledroneObservableRoomDelegate?
    
    init(name: String, scaledrone: Scaledrone) {
        self.name = name
        self.scaledrone = scaledrone
        self.members = []
    }
    
    public func publish(message: Any) {
        scaledrone.publish(message: message, room: self.name)
    }
    
}

public class ScaledroneMember {
    public let id: String
    public let authData: Any?
    public let clientData: Any?
    
    init(id: String, authData: Any?, clientData: Any?) {
        self.id = id
        self.authData = authData
        self.clientData = clientData
    }
    
    public var description: String {
        return "Member: \(id) authData: \(authData ?? "nil") clientData: \(clientData ?? "nil")"
    }
}

public struct ScaledroneMessage {
  public let data: Any
  public let memberID: String?
  public let time: Date?
  public let member: ScaledroneMember?
  public let messageID: String?
}

func convertJSONMessageToDictionary(text: String) -> [String: Any] {
    if let message = text.data(using: .utf8) {
        do {
            var json = try JSONSerialization.jsonObject(with: message, options: []) as! [String: Any]
            if let data = json["data"] as? [[String: Any]] {
                json["data"] = data
            }
            return json
        } catch {
            print(error.localizedDescription)
        }
    }
    return [:]
}

func convertAnyToMember(any: Any?) -> ScaledroneMember {
    let dic = any as! [String : Any]
    return ScaledroneMember(id: dic["id"] as! String, authData: dic["authData"], clientData: dic["clientData"])
}

func convertAnyToMembers(any: Any?) -> [ScaledroneMember] {
    let list = any as! [Any]
    return list.map({
        (value: Any) -> ScaledroneMember in return convertAnyToMember(any: value)
    })
}
