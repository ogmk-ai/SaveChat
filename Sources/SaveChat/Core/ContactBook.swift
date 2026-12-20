import Contacts
import Foundation

/// Maps phone numbers and email addresses to names from the Mac's Contacts app.
/// If access is refused, everything still works and handles are shown as-is.
final class ContactBook: NameResolver, @unchecked Sendable {
    private var names: [String: String] = [:]
    private(set) var authorized = false

    func load() async {
        let store = CNContactStore()
        let granted: Bool
        do {
            granted = try await store.requestAccess(for: .contacts)
        } catch {
            granted = false
        }
        authorized = granted
        guard granted else { return }

        let keys: [CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
        ]
        var map: [String: String] = [:]
        let request = CNContactFetchRequest(keysToFetch: keys)
        try? store.enumerateContacts(with: request) { contact, _ in
            let full = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
            let name = full.isEmpty ? contact.organizationName : full
            guard !name.isEmpty else { return }
            for phone in contact.phoneNumbers {
                map[HandleFormat.normalize(phone.value.stringValue)] = name
            }
            for email in contact.emailAddresses {
                map[HandleFormat.normalize(email.value as String)] = name
            }
        }
        names = map
    }

    func name(for handle: String) -> String? {
        names[HandleFormat.normalize(handle)]
    }
}
