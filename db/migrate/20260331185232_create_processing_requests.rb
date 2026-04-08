class CreateProcessingRequests < ActiveRecord::Migration[8.1]
  def change
    create_table :processing_requests do |t|
      t.string :idempotency_key, null: false
      t.string :request_type, null: false
      t.text :payload
      t.string :status, null: false, default: "pending"
      t.text :result
      t.text :error_message
      t.integer :attempts, null: false, default: 0
      t.integer :lock_version, null: false, default: 0
      t.datetime :started_at
      t.datetime :completed_at

      t.timestamps
    end
    add_index :processing_requests, :idempotency_key, unique: true
    add_index :processing_requests, :status
  end
end
