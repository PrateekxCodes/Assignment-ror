Rails.application.routes.draw do
  # Liveness: returns 200 if the app boots with no exceptions
  get "up" => "rails/health#show", as: :rails_health_check

  # Readiness: checks DB + Redis connectivity
  get "health/readiness" => "health#readiness"

  namespace :api do
    namespace :v1 do
      resources :processing_requests, only: %i[create show index] do
        member do
          post :cancel
          post :retry, action: :retry_request
        end
      end
    end
  end
end
