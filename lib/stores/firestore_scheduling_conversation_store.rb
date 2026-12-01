# frozen_string_literal: true

class FirestoreSchedulingConversationStore
  COLLECTION = "scheduling_conversations"

  def initialize(firestore:)
    @firestore = firestore
    @collection = firestore.col(COLLECTION)
  end

  def read(key) = encrypted_record(@collection.doc(key).get)

  def update(key)
    ref = @collection.doc(key)
    completion_marker = Object.new
    result = nil
    transaction_result = @firestore.transaction do |transaction|
      replacement, result = yield encrypted_record(transaction.get(ref))
      transaction.set(ref, { enc: replacement }) unless replacement.nil?
      completion_marker
    end
    unless transaction_result.equal?(completion_marker)
      raise "Firestore scheduling conversation transaction completion could not be confirmed"
    end

    result
  end

  private

  def encrypted_record(snapshot)
    return unless snapshot.exists?

    blob = snapshot[:enc]
    raise IOError, "invalid Firestore scheduling conversation record" unless blob.is_a?(String)

    blob
  end
end
