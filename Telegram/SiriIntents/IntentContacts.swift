import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import Contacts
import Intents

func formatPhoneNumber(_ value: String) -> String {
    if value.hasPrefix("+") {
        return value
    } else {
        return "+\(value)"
    }
}

struct MatchingDeviceContact {
    let stableId: String
    let firstName: String
    let lastName: String
    let phoneNumbers: [String]
    let peerIds: [PeerId]
}

enum IntentContactsError {
    case generic
}

private let phonebookUsernamePathPrefix = "@id"
private let phonebookUsernamePrefix = "https://t.me/" + phonebookUsernamePathPrefix

private func parseAppSpecificContactReference(_ value: String) -> [PeerId] {
    if !value.hasPrefix(phonebookUsernamePrefix) {
        return []
    }
    let idString = String(value[value.index(value.startIndex, offsetBy: phonebookUsernamePrefix.count)...])
    guard let rawValue = Int64(idString) else {
        return []
    }
    
    var result: [PeerId] = []
    var seen = Set<PeerId>()
    
    let addPeerId: (PeerId) -> Void = { peerId in
        if seen.insert(peerId).inserted {
            result.append(peerId)
        }
    }
    
    // Bot API channel/supergroup ids are formatted as -100<channelId>.
    if idString.hasPrefix("-100"), let channelId = Int64(idString.dropFirst(4)), channelId > 0 {
        addPeerId(PeerId(namespace: Namespaces.Peer.CloudChannel, id: PeerId.Id._internalFromInt64Value(channelId)))
        return result
    }
    
    // Bot API basic group ids are negative.
    if rawValue < 0 {
        addPeerId(PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(-rawValue)))
        return result
    }
    
    // Accept fully encoded PeerId Int64 values.
    let decodedPeerId = PeerId(rawValue)
    if decodedPeerId.namespace == Namespaces.Peer.CloudUser || decodedPeerId.namespace == Namespaces.Peer.CloudGroup || decodedPeerId.namespace == Namespaces.Peer.CloudChannel {
        addPeerId(decodedPeerId)
    }
    
    // Legacy @id links only encode the raw id component, so allow group/channel
    // variants in addition to the user variant for disambiguation.
    let legacyId = PeerId.Id._internalFromInt64Value(rawValue)
    addPeerId(PeerId(namespace: Namespaces.Peer.CloudUser, id: legacyId))
    addPeerId(PeerId(namespace: Namespaces.Peer.CloudGroup, id: legacyId))
    addPeerId(PeerId(namespace: Namespaces.Peer.CloudChannel, id: legacyId))
    
    return result
}

private func cleanPhoneNumber(_ text: String) -> String {
    var result = ""
    for c in text {
        if c == "+" {
            if result.isEmpty {
                result += String(c)
            }
        } else if c >= "0" && c <= "9" {
            result += String(c)
        }
    }
    return result
}

@available(iOSApplicationExtension 10.0, iOS 10.0, *)
func matchingDeviceContacts(stableIds: [String]) -> Signal<[MatchingDeviceContact], IntentContactsError> {
    guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
        return .fail(.generic)
    }
    let store = CNContactStore()
    guard let contacts = try? store.unifiedContacts(matching: CNContact.predicateForContacts(withIdentifiers: stableIds), keysToFetch: [CNContactFormatter.descriptorForRequiredKeys(for: .fullName), CNContactPhoneNumbersKey as CNKeyDescriptor, CNContactUrlAddressesKey as CNKeyDescriptor]) else {
        return .fail(.generic)
    }
    
    return .single(contacts.map({ contact in
        let phoneNumbers = contact.phoneNumbers.compactMap({ number -> String? in
            if !number.value.stringValue.isEmpty {
                return cleanPhoneNumber(number.value.stringValue)
            } else {
                return nil
            }
        })
        
        var contactPeerIds: [PeerId] = []
        var contactPeerIdSet = Set<PeerId>()
        for address in contact.urlAddresses {
            if address.label == "Telegram" {
                for peerId in parseAppSpecificContactReference(address.value as String) {
                    if contactPeerIdSet.insert(peerId).inserted {
                        contactPeerIds.append(peerId)
                    }
                }
            }
        }
        
        return MatchingDeviceContact(stableId: contact.identifier, firstName: contact.givenName, lastName: contact.familyName, phoneNumbers: phoneNumbers, peerIds: contactPeerIds)
    }))
}

private func matchPhoneNumbers(_ lhs: String, _ rhs: String) -> Bool {
    if lhs.count < 10 && lhs.count == rhs.count {
        return lhs == rhs
    } else if lhs.count >= 10 && rhs.count >= 10 && lhs.suffix(10) == rhs.suffix(10) {
        return true
    } else {
        return false
    }
}

private func normalizedPeerLookupName(_ value: String) -> String {
    return value
    .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
    .trimmingCharacters(in: .whitespacesAndNewlines)
}

func matchingCloudContacts(postbox: Postbox, contacts: [MatchingDeviceContact], allowedNamespaces: Set<PeerId.Namespace>) -> Signal<[(String, Peer)], NoError> {
    return postbox.transaction { transaction -> [(String, Peer)] in
        var result: [(String, Peer)] = []
        let contactPeerIds = Set(transaction.getContactPeerIds().filter { allowedNamespaces.contains($0.namespace) })
        var eligiblePeerIds = contactPeerIds
        
        // Include open root chat peers that are not contacts.
        // This allows Siri matching by Telegram app-specific peer id URL for
        // peers already present in chat list (e.g. bots, groups).
        for chatPeer in transaction.getChatListPeers(groupId: .root, filterPredicate: nil, additionalFilter: nil) {
            let peerId = chatPeer.id
            if contactPeerIds.contains(peerId) {
                continue
            }
            if !allowedNamespaces.contains(peerId.namespace) {
                continue
            }
            if !chatPeer.isDeleted {
                eligiblePeerIds.insert(peerId)
            }
        }
        
        outer: for peerId in eligiblePeerIds {
            if let peer = transaction.getPeer(peerId) {
                for contact in contacts {
                    if contact.peerIds.contains(peerId) {
                        result.append((contact.stableId, peer))
                        continue outer
                    } else if let user = peer as? TelegramUser, contactPeerIds.contains(peerId), let peerPhoneNumber = user.phone {
                        for contactPhoneNumber in contact.phoneNumbers {
                            if matchPhoneNumbers(contactPhoneNumber, peerPhoneNumber) {
                                result.append((contact.stableId, user))
                                continue outer
                            }
                        }
                    }
                }
            }
        }
        return result
    }
}

func matchingCloudPeersByName(postbox: Postbox, names: [String], allowedNamespaces: Set<PeerId.Namespace>, limit: Int = 8) -> Signal<[Peer], NoError> {
    return postbox.transaction { transaction -> [Peer] in
        let normalizedNames = Set(names.map(normalizedPeerLookupName).filter { !$0.isEmpty })
        guard !normalizedNames.isEmpty else {
            return []
        }
        
        var result: [Peer] = []
        var resultPeerIds = Set<PeerId>()
        
        func appendIfMatches(_ peer: Peer) {
            guard allowedNamespaces.contains(peer.id.namespace), !peer.isDeleted else {
                return
            }
            let normalizedTitle = normalizedPeerLookupName(peer.debugDisplayTitle)
            guard normalizedNames.contains(normalizedTitle) else {
                return
            }
            if resultPeerIds.insert(peer.id).inserted {
                result.append(peer)
            }
        }
        
        for peerId in transaction.getContactPeerIds() {
            if let peer = transaction.getPeer(peerId) {
                appendIfMatches(peer)
                if result.count >= limit {
                    return result
                }
            }
        }
        
        for chatPeer in transaction.getChatListPeers(groupId: .root, filterPredicate: nil, additionalFilter: nil) {
            appendIfMatches(chatPeer)
            if result.count >= limit {
                return result
            }
        }
        
        return result
    }
}

func matchingCloudContact(postbox: Postbox, peerId: PeerId) -> Signal<TelegramUser?, NoError> {
    return postbox.transaction { transaction -> TelegramUser? in
        if let user = transaction.getPeer(peerId) as? TelegramUser {
            return user
        } else {
            return nil
        }
    }
}

func matchingCloudPeer(postbox: Postbox, peerId: PeerId) -> Signal<Peer?, NoError> {
    return postbox.transaction { transaction -> Peer? in
        return transaction.getPeer(peerId)
    }
}

@available(iOSApplicationExtension 10.0, iOS 10.0, *)
func personWithUser(stableId: String, user: TelegramUser) -> INPerson {
    var nameComponents = PersonNameComponents()
    nameComponents.givenName = user.firstName
    nameComponents.familyName = user.lastName
    let personHandle: INPersonHandle
    if let phone = user.phone {
        personHandle = INPersonHandle(value: formatPhoneNumber(phone), type: .phoneNumber)
    } else if let username = user.addressName {
        personHandle = INPersonHandle(value: "@\(username)", type: .unknown)
    } else {
        personHandle = INPersonHandle(value: user.nameOrPhone, type: .unknown)
    }
    
    return INPerson(personHandle: personHandle, nameComponents: nameComponents, displayName: user.debugDisplayTitle, image: nil, contactIdentifier: stableId, customIdentifier: "tg\(user.id.toInt64())")
}

@available(iOSApplicationExtension 10.0, iOS 10.0, *)
func personWithPeer(stableId: String, peer: Peer) -> INPerson {
    if let user = peer as? TelegramUser {
        return personWithUser(stableId: stableId, user: user)
    }
    
    var nameComponents = PersonNameComponents()
    let displayName = peer.debugDisplayTitle
    nameComponents.givenName = displayName
    let personHandle = INPersonHandle(value: displayName, type: .unknown)
    return INPerson(personHandle: personHandle, nameComponents: nameComponents, displayName: displayName, image: nil, contactIdentifier: stableId, customIdentifier: "tg\(peer.id.toInt64())")
}
