/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package v1alpha1

import (
	"slices"
	"strings"
)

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

// TenantOperatorClientIdentity is the first DNS SAN of the tenant operator's platform-ca client
// certificate, the name apps list as an internal client. No tenant certificate can carry it: a
// service certificate's SANs are the blueprint name, which has no dots, and names under tenant-*.
const TenantOperatorClientIdentity = "tlm-tenant-operator.tlm-system.svc"

// ReservedNamePrefix starts names TLM keeps for itself: blueprints and generated Secrets can't use it.
const ReservedNamePrefix = "tlm-"

// reservedServiceNames collide with objects every tenant namespace already has: the built-in
// ServiceAccount and the platform collector Service.
var reservedServiceNames = []string{"default", "otel-collector"}

// IsReservedServiceName reports whether a blueprint, and so a tenant service, may not use name.
// The ServiceBlueprint CRD has the same rule in CEL.
func IsReservedServiceName(name string) bool {
	return strings.HasPrefix(name, ReservedNamePrefix) || slices.Contains(reservedServiceNames, name)
}
