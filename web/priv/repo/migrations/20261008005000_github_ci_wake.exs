defmodule Agentboard.Repo.Migrations.GithubCiWake do
  use Ecto.Migration

  # Schema 50: signed GitHub hook delivery dedupe, PR seat labels and one CI
  # wake per PR head. Bodies, signatures and provider credentials are not kept.
  def up do
    create table(:github_hook_deliveries, primary_key: false) do
      add(:id, :text, primary_key: true)
      add(:event, :text, null: false)
      add(:received_at, :utc_datetime_usec, null: false)
    end

    create(index(:github_hook_deliveries, [:received_at]))

    create table(:github_pr_seats, primary_key: false) do
      add(:repository, :text, primary_key: true)
      add(:number, :bigint, primary_key: true)
      add(:seat_id, :text)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create table(:github_ci_wakes, primary_key: false) do
      add(:repository, :text, primary_key: true)
      add(:number, :bigint, primary_key: true)
      add(:head_sha, :text, primary_key: true)
      add(:recipient_id, :text, null: false)
      add(:message_id, references(:messages, type: :bigint, on_delete: :restrict))
      add(:created_at, :utc_datetime_usec, null: false)
    end

    execute("UPDATE board_schema SET version=GREATEST(version,50) WHERE id=1")
  end

  def down, do: raise("Retain CI wake evidence; use compatible code")
end
