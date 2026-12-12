package v1alpha1

// Plan is a tenant's commercial plan. It drives which blueprints are eligible and the
// plan values resolved from operator config.
// +kubebuilder:validation:Enum=free;subscription
type Plan string

const (
	// PlanFree is the free plan.
	PlanFree Plan = "free"
	// PlanSubscription is the paid subscription plan.
	PlanSubscription Plan = "subscription"
)
