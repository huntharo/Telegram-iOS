import Foundation
import UIKit
import Intents
import os.log
import Display
import Postbox
import TelegramCore
import SwiftSignalKit
import TelegramUIPreferences
import TelegramPresentationData
import AvatarNode
import AccountContext

private let savedMessagesAvatar: UIImage = {
    return generateImage(CGSize(width: 60.0, height: 60.0), rotatedContext: { size, context in
        var locations: [CGFloat] = [1.0, 0.0]
               
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let gradient = CGGradient(colorsSpace: colorSpace, colors: [UIColor(rgb: 0x2a9ef1).cgColor, UIColor(rgb: 0x72d5fd).cgColor] as CFArray, locations: &locations)!
               
        context.drawLinearGradient(gradient, start: CGPoint(), end: CGPoint(x: 0.0, y: size.height), options: CGGradientDrawingOptions())
        
        let factor = size.width / 60.0
        context.translateBy(x: size.width / 2.0, y: size.height / 2.0)
        context.scaleBy(x: factor, y: -factor)
        context.translateBy(x: -size.width / 2.0, y: -size.height / 2.0)
        
        if let savedMessagesIcon = generateTintedImage(image: UIImage(bundleImageName: "Avatar/SavedMessagesIcon"), color: .white) {
            context.draw(savedMessagesIcon.cgImage!, in: CGRect(origin: CGPoint(x: floor((size.width - savedMessagesIcon.size.width) / 2.0), y: floor((size.height - savedMessagesIcon.size.height) / 2.0)), size: savedMessagesIcon.size))
        }
    })!
}()

public enum SendMessageIntentContext {
    case chat
    case share
}

public enum SendMessageIntentSubject: CaseIterable {
    case contact
    case savedMessages
    case privateChat
    case group
    
    func toString() -> String {
        switch self {
            case .contact:
                return "contact"
            case .savedMessages:
                return "savedMessages"
            case .privateChat:
                return "privateChat"
            case .group:
                return "group"
        }
    }
}

private func sendMessageIntentContextString(_ context: SendMessageIntentContext) -> String {
    switch context {
        case .chat:
            return "chat"
        case .share:
            return "share"
    }
}

private func intentsLog(_ message: String) {
    os_log("%{public}@", log: .default, type: .error, "[TelegramIntents] \(message)")
    NSLog("[TelegramIntents] %@", message)
}

public func donateSendMessageIntent(account: Account, sharedContext: SharedAccountContext, intentContext: SendMessageIntentContext, peerIds: [PeerId]) {
    if #available(iOSApplicationExtension 13.2, iOS 13.2, *) {
        let additionalRecentGroupsLimit = 20
        let additionalRecentChatsScanCount = 200
        intentsLog("donateSendMessageIntent start context=\(sendMessageIntentContextString(intentContext)) inputCount=\(peerIds.count) inputPreview=\(Array(peerIds.prefix(10)).map { $0.toInt64() })")
        
        let _ = (sharedContext.accountManager.transaction { transaction -> Bool in
            if case .none = transaction.getAccessChallengeData() {
                return true
            } else {
                return false
            }
        }
        |> mapToSignal { unlocked -> Signal<[(Peer, SendMessageIntentSubject, UIImage?)], NoError> in
            if unlocked {
                return sharedContext.accountManager.sharedData(keys: [ApplicationSpecificSharedDataKeys.intentsSettings])
                |> take(1)
                |> mapToSignal { sharedData -> Signal<[(Peer, SendMessageIntentSubject)], NoError> in
                    let settings = sharedData.entries[ApplicationSpecificSharedDataKeys.intentsSettings]?.get(IntentsSettings.self) ?? IntentsSettings.defaultSettings
                    intentsLog("settings contacts=\(settings.contacts) private=\(settings.privateChats) saved=\(settings.savedMessages) groups=\(settings.groups) onlyShared=\(settings.onlyShared)")
                    if let accountId = settings.account, accountId != account.peerId {
                        intentsLog("donation skipped: different selected account")
                        return .single([])
                    }
                    if case .chat = intentContext, settings.onlyShared {
                        intentsLog("donation skipped: onlyShared enabled for chat context")
                        return .single([])
                    }
                    
                    let resolvedPeerIds: Signal<[PeerId], NoError>
                    if settings.groups {
                        resolvedPeerIds = account.postbox.transaction { transaction -> [PeerId] in
                            var result: [PeerId] = []
                            var resultSet = Set<PeerId>()
                            
                            for peerId in peerIds {
                                if resultSet.insert(peerId).inserted {
                                    result.append(peerId)
                                }
                            }
                            
                            var addedGroupCount = 0
                            for renderedPeer in transaction.getTopChatListEntries(groupId: .root, count: additionalRecentChatsScanCount) {
                                guard let peer = renderedPeer.peer, !peer.isDeleted, !(peer is TelegramSecretChat) else {
                                    continue
                                }
                                
                                let isGroup: Bool
                                if peer.id.namespace == Namespaces.Peer.CloudGroup {
                                    isGroup = true
                                } else if let channel = peer as? TelegramChannel, case .group = channel.info {
                                    isGroup = true
                                } else {
                                    isGroup = false
                                }
                                
                                if !isGroup {
                                    continue
                                }
                                
                                if resultSet.insert(peer.id).inserted {
                                    result.append(peer.id)
                                    addedGroupCount += 1
                                    if addedGroupCount >= additionalRecentGroupsLimit {
                                        break
                                    }
                                }
                            }
                            
                            intentsLog("resolvedPeerIds with recent groups: base=\(peerIds.count) addedGroups=\(addedGroupCount) total=\(result.count)")
                            return result
                        }
                    } else {
                        intentsLog("resolvedPeerIds without groups: total=\(peerIds.count)")
                        resolvedPeerIds = .single(peerIds)
                    }
                    
                    return resolvedPeerIds
                    |> mapToSignal { resolvedPeerIds -> Signal<[(Peer, SendMessageIntentSubject)], NoError> in
                        intentsLog("classifying resolvedPeerIds count=\(resolvedPeerIds.count) preview=\(Array(resolvedPeerIds.prefix(20)).map { $0.toInt64() })")
                        let explicitPeerIds = Set(peerIds)
                        return TelegramEngine(account: account).data.get(
                            EngineDataMap(resolvedPeerIds.map(TelegramEngine.EngineData.Item.Peer.Peer.init)),
                            EngineDataMap(resolvedPeerIds.map(TelegramEngine.EngineData.Item.Peer.IsContact.init)),
                            EngineDataMap(resolvedPeerIds.map(TelegramEngine.EngineData.Item.Messages.ChatListGroup.init))
                        )
                        |> map { peerMap, isContactMap, chatListGroupMap -> [(Peer, SendMessageIntentSubject)] in
                            var peers: [(Peer, SendMessageIntentSubject)] = []
                            var contactsCount = 0
                            var privateChatsCount = 0
                            var groupsCount = 0
                            var savedMessagesCount = 0
                            for peerId in resolvedPeerIds {
                                if peerId.namespace != Namespaces.Peer.SecretChat, let maybePeer = peerMap[peerId], let peer = maybePeer {
                                    var subject: SendMessageIntentSubject?
                                    let chatListGroup = chatListGroupMap[peerId]
                                    if chatListGroup == .archive {
                                        continue
                                    }
                                    let isExplicitPeer = explicitPeerIds.contains(peerId)
                                    if peerId.namespace == Namespaces.Peer.CloudUser {
                                        if peerId == account.peerId {
                                            if !settings.savedMessages && !isExplicitPeer {
                                                continue
                                            }
                                            subject = .savedMessages
                                            savedMessagesCount += 1
                                        } else if let isContact = isContactMap[peerId], isContact {
                                            if !settings.contacts && !isExplicitPeer {
                                                continue
                                            }
                                            subject = .contact
                                            contactsCount += 1
                                        } else {
                                            if !settings.privateChats && !isExplicitPeer {
                                                continue
                                            }
                                            subject = .privateChat
                                            privateChatsCount += 1
                                        }
                                    } else if peerId.namespace == Namespaces.Peer.CloudGroup {
                                        if !settings.groups && !isExplicitPeer {
                                            continue
                                        }
                                        subject = .group
                                        groupsCount += 1
                                    } else if case let .channel(peer) = peer {
                                        if case .group = peer.info {
                                            if !settings.groups && !isExplicitPeer {
                                                continue
                                            }
                                            subject = .group
                                            groupsCount += 1
                                        } else {
                                            continue
                                        }
                                    } else {
                                        continue
                                    }
                                    
                                    if let subject = subject {
                                        peers.append((peer._asPeer(), subject))
                                    }
                                }
                            }
                            intentsLog("classified candidates total=\(peers.count) saved=\(savedMessagesCount) contacts=\(contactsCount) private=\(privateChatsCount) groups=\(groupsCount)")
                            return peers
                        }
                    }
                }
                |> mapToSignal { peers -> Signal<[(Peer, SendMessageIntentSubject, UIImage?)], NoError> in
                    var signals: [Signal<(Peer, SendMessageIntentSubject, UIImage?), NoError>] = []
                    for (peer, subject) in peers {
                        if peer.id == account.peerId {
                            signals.append(.single((peer, subject, savedMessagesAvatar)))
                        } else {
                            let peerAndAvatar = (peerAvatarImage(account: account, peerReference: PeerReference(peer), authorOfMessage: nil, representation: peer.smallProfileImage, clipStyle: .none) ?? .single(nil))
                            |> map { imageVersions -> (Peer, SendMessageIntentSubject, UIImage?) in
                                var avatarImage: UIImage?
                                if let image = imageVersions?.0 {
                                    avatarImage = image
                                } else {
                                    let avatarFont = avatarPlaceholderFont(size: 26.0)
                                    let size = CGSize(width: 60.0, height: 60.0)
                                    if let image = generateImage(size, rotatedContext: { size, context in
                                        context.clear(CGRect(origin: CGPoint(), size: size))
                                        
                                        drawPeerAvatarLetters(context: context, size: CGSize(width: size.width, height: size.height), font: avatarFont, letters: peer.displayLetters, peerId: peer.id, nameColor: peer.nameColor)
                                    })?.withRenderingMode(.alwaysOriginal) {
                                        avatarImage = image
                                    }
                                }
                                return (peer, subject, avatarImage)
                            }
                            signals.append(peerAndAvatar)
                        }
                    }
                    return combineLatest(signals)
                }
            } else {
                intentsLog("donation skipped: account locked")
                return .single([])
            }
        }
        |> deliverOnMainQueue).start(next: { peers in
            let presentationData = sharedContext.currentPresentationData.with { $0 }
            intentsLog("donation pass donatingCount=\(peers.count)")
            
            for (peer, subject, avatarImage) in peers {
                let recipientHandle = INPersonHandle(value: "tg\(peer.id.toInt64())", type: .unknown)
                let displayTitle: String
                var nameComponents = PersonNameComponents()
                
                if let peer = peer as? TelegramUser {
                    if peer.botInfo != nil || peer.flags.contains(.isSupport) {
                        intentsLog("donation skipped peerId=\(peer.id.toInt64()) reason=bot_or_support subject=\(subject.toString())")
                        continue
                    }
                    
                    if peer.id == account.peerId {
                        displayTitle = presentationData.strings.DialogList_SavedMessages
                        nameComponents.givenName = displayTitle
                    } else {
                        displayTitle = EnginePeer(peer).displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)
                        nameComponents.givenName = peer.firstName
                        nameComponents.familyName = peer.lastName
                    }
                } else {
                    displayTitle = EnginePeer(peer).compactDisplayTitle
                    nameComponents.givenName = displayTitle
                }
                
                var personImage: INImage?
                if let avatarImage = avatarImage, let avatarImageData = avatarImage.jpegData(compressionQuality: 0.8) {
                    personImage = INImage(imageData: avatarImageData)
                }
                
                let recipient = INPerson(personHandle: recipientHandle, nameComponents: nameComponents, displayName: displayTitle, image: personImage, contactIdentifier: nil, customIdentifier: "tg\(peer.id.toInt64())")
                let conversationIdentifier = "tg\(peer.id.toInt64())"
                let groupIdentifier = "sendMessage_\(peer.id.toInt64())"
                intentsLog("donating intent subject=\(subject.toString()) peerId=\(peer.id.toInt64()) conversationIdentifier=\(conversationIdentifier) groupIdentifier=\(groupIdentifier) title=\(displayTitle)")
                
                let intent = INSendMessageIntent(recipients: [recipient], content: nil, speakableGroupName: INSpeakableString(spokenPhrase: displayTitle), conversationIdentifier: conversationIdentifier, serviceName: nil, sender: nil)
                let interaction = INInteraction(intent: intent, response: nil)
                interaction.direction = .outgoing
                interaction.identifier = groupIdentifier
                interaction.groupIdentifier = groupIdentifier
                interaction.donate { error in
                    if let error = error {
                        intentsLog("donation error peerId=\(peer.id.toInt64()) subject=\(subject.toString()) error=\(error.localizedDescription)")
                    } else {
                        intentsLog("donation success peerId=\(peer.id.toInt64()) subject=\(subject.toString())")
                    }
                }
            }
        })
    }
}

public func donateStartupRecentGroupSendMessageIntents(account: Account, sharedContext: SharedAccountContext, maxCount: Int = 20, scanCount: Int = 200) {
    if #available(iOSApplicationExtension 13.2, iOS 13.2, *) {
        let _ = (account.postbox.transaction { transaction -> [PeerId] in
            var result: [PeerId] = []
            var seen = Set<PeerId>()
            
            for renderedPeer in transaction.getTopChatListEntries(groupId: .root, count: scanCount) {
                guard let peer = renderedPeer.peer, !peer.isDeleted, !(peer is TelegramSecretChat) else {
                    continue
                }
                
                let isGroup: Bool
                if peer.id.namespace == Namespaces.Peer.CloudGroup {
                    isGroup = true
                } else if let channel = peer as? TelegramChannel, case .group = channel.info {
                    isGroup = true
                } else {
                    isGroup = false
                }
                
                if !isGroup {
                    continue
                }
                
                if seen.insert(peer.id).inserted {
                    result.append(peer.id)
                    if result.count >= maxCount {
                        break
                    }
                }
            }
            
            return result
        }
        |> deliverOnMainQueue).start(next: { peerIds in
            intentsLog("startup donation candidates groups=\(peerIds.count) preview=\(Array(peerIds.prefix(20)).map { $0.toInt64() })")
            if !peerIds.isEmpty {
                donateSendMessageIntent(account: account, sharedContext: sharedContext, intentContext: .chat, peerIds: peerIds)
            }
        })
    }
}

public func deleteSendMessageIntents(peerId: PeerId) {
    if #available(iOS 10.0, *) {
        intentsLog("deleteSendMessageIntents peerId=\(peerId.toInt64())")
        INInteraction.delete(with: "sendMessage_\(peerId.toInt64())")
    }
}

public func deleteAllSendMessageIntents() {
    if #available(iOS 10.0, *) {
        intentsLog("deleteAllSendMessageIntents")
        INInteraction.deleteAll()
    }
}
