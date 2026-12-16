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

// Package rollup turns what the reconciler observed into Tenant conditions, services[] and phase.
package rollup

import (
	"fmt"
	"slices"
	"strings"

	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/ingress"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/readiness"
)

// Reasons of NamespaceReady.
const (
	ReasonNamespaceReady        = "NamespaceReady"
	ReasonNamespaceProvisioning = "NamespaceProvisioning"
	ReasonNamespaceFailed       = "NamespaceFailed"
	ReasonNamespaceConflict     = "NamespaceConflict"
	// ReasonApplyFailed is shared by NamespaceReady, <Blueprint>ServiceReady and IngressReady.
	ReasonApplyFailed = "ApplyFailed"
)

// Reasons of <Blueprint>ServiceReady set before the child CR is read; the others are in readiness.
const (
	ReasonBlueprintInvalid        = "BlueprintInvalid"
	ReasonDependencyCycle         = "DependencyCycle"
	ReasonDependencyNotApplicable = "DependencyNotApplicable"
	ReasonValueMappingFailed      = "ValueMappingFailed"
	ReasonTargetKindNotServed     = "TargetKindNotServed"
	ReasonDependenciesNotReady    = "DependenciesNotReady"
	ReasonChildConflict           = "ChildConflict"
	// ReasonParameterInvalid means a Tenant parameter breaks the blueprint's parameter schema, which
	// happens only when the blueprint changed after the Tenant was admitted.
	ReasonParameterInvalid = "ParameterInvalid"
	// ReasonSecretConflict means a generated Secret is held by another owner, or is declared by an
	// earlier blueprint too, so the child that would read it is held back.
	ReasonSecretConflict = "SecretConflict"
)

// Reasons of TenantReady.
const (
	ReasonTenantReady       = "TenantReady"
	ReasonNamespaceNotReady = "NamespaceNotReady"
	ReasonServicesNotReady  = "ServicesNotReady"
	ReasonIngressNotReady   = "IngressNotReady"
)

// Reasons of TenantReady and NamespaceReady while the finalizer runs. They are waits, not failures:
// DeletionBlocked says the deletion has taken longer than --deletion-blocked-after.
const (
	ReasonDeleting        = "Deleting"
	ReasonDeletionBlocked = "DeletionBlocked"
)

// IsDeletion reports whether reason is one the finalizer writes.
func IsDeletion(reason string) bool {
	return reason == ReasonDeleting || reason == ReasonDeletionBlocked
}

// failureReasons need a change to the catalog, the Tenant or the cluster; the others are waits.
var failureReasons = map[string]bool{
	ReasonNamespaceFailed:                     true,
	ReasonNamespaceConflict:                   true,
	ReasonApplyFailed:                         true,
	ReasonBlueprintInvalid:                    true,
	ReasonDependencyCycle:                     true,
	ReasonDependencyNotApplicable:             true,
	ReasonValueMappingFailed:                  true,
	ReasonTargetKindNotServed:                 true,
	ReasonChildConflict:                       true,
	ReasonParameterInvalid:                    true,
	ReasonSecretConflict:                      true,
	readiness.ReasonIrreconcilable:            true,
	readiness.ReasonManifestUnreadable:        true,
	ingress.ReasonPathConflict:                true,
	ingress.ReasonRouteNotAccepted:            true,
	ingress.ReasonBackendTLSPolicyNotAccepted: true,
	ingress.ReasonRouteConflict:               true,
	ingress.ReasonSubdomainConflict:           true,
}

// IsFailure reports whether reason is a failure rather than a wait.
func IsFailure(reason string) bool { return failureReasons[reason] }

// ServiceOutcome is the readiness of one applicable blueprint.
type ServiceOutcome struct {
	Blueprint string
	Result    readiness.Result
}

// Inputs is everything one reconcile observed.
type Inputs struct {
	Generation int64
	Namespace  metav1.Condition
	// Services holds the applicable blueprints only, sorted by name.
	Services []ServiceOutcome
	Ingress  metav1.Condition
	// DesiredChanged is set while the ExtendedNamespace's Ready condition is for an older generation,
	// which only our own spec changes cause, so a not-ready namespace is in progress.
	DesiredChanged bool
	// IngressInProgress says a not-ready Ingress is waiting for the Gateway or for a routed child.
	IngressInProgress bool
}

// RolloutInProgress reports whether every input that isn't ready is still moving toward ready:
// a namespace we just changed, services that wait for a dependency or roll out by their workloads'
// own status, and an ingress the Gateway hasn't processed yet.
func RolloutInProgress(in Inputs) bool {
	if in.Namespace.Status != metav1.ConditionTrue && !in.DesiredChanged {
		return false
	}
	for _, s := range in.Services {
		if !s.Result.Ready && !s.Result.InProgress && s.Result.Reason != ReasonDependenciesNotReady {
			return false
		}
	}
	return in.Ingress.Status == metav1.ConditionTrue || in.IngressInProgress
}

const serviceReadySuffix = "ServiceReady"

// Condition builds a condition for the Tenant's current generation.
func Condition(condType string, ready bool, reason, message string, gen int64) metav1.Condition {
	status := metav1.ConditionFalse
	if ready {
		status = metav1.ConditionTrue
	}
	return metav1.Condition{Type: condType, Status: status, Reason: reason, Message: message, ObservedGeneration: gen}
}

// ServiceCondition is the <Blueprint>ServiceReady condition of o.
func ServiceCondition(o ServiceOutcome, gen int64) metav1.Condition {
	return Condition(tlmv1alpha1.ServiceReadyConditionType(o.Blueprint), o.Result.Ready, o.Result.Reason, o.Result.Message, gen)
}

// NamespaceCondition mirrors the ExtendedNamespace's Ready condition into NamespaceReady.
// en is nil until the ExtendedNamespace has been read back.
func NamespaceCondition(tenant string, en *tlmv1alpha1.ExtendedNamespace, gen int64) metav1.Condition {
	t := tlmv1alpha1.TenantConditionNamespaceReady
	if en == nil {
		return Condition(t, false, ReasonNamespaceProvisioning, fmt.Sprintf("waiting for ExtendedNamespace %s: Ready condition missing", tenant), gen)
	}
	ready := meta.FindStatusCondition(en.Status.Conditions, tlmv1alpha1.ExtendedNamespaceConditionReady)
	switch {
	case ready == nil:
		return Condition(t, false, ReasonNamespaceProvisioning, fmt.Sprintf("waiting for ExtendedNamespace %s: Ready condition missing", tenant), gen)
	case ready.ObservedGeneration < en.Generation:
		return Condition(t, false, ReasonNamespaceProvisioning,
			fmt.Sprintf("waiting for ExtendedNamespace %s: Ready condition is for generation %d, not %d", tenant, ready.ObservedGeneration, en.Generation), gen)
	case ready.Reason == tlmv1alpha1.ExtendedNamespaceReasonTerminating:
		return Condition(t, false, ReasonDeleting, fmt.Sprintf("ExtendedNamespace %s: %s", tenant, ready.Message), gen)
	case ready.Status == metav1.ConditionTrue:
		return Condition(t, true, ReasonNamespaceReady, fmt.Sprintf("namespace tenant-%s and its prerequisites are ready", tenant), gen)
	case ready.Reason == tlmv1alpha1.ExtendedNamespaceReasonNamespaceNotReady || ready.Reason == tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady:
		return Condition(t, false, ReasonNamespaceProvisioning, fmt.Sprintf("waiting for ExtendedNamespace %s: %s: %s", tenant, ready.Reason, ready.Message), gen)
	default:
		return Condition(t, false, ReasonNamespaceFailed, fmt.Sprintf("ExtendedNamespace %s: %s: %s", tenant, ready.Reason, ready.Message), gen)
	}
}

// TenantReady is True only when NamespaceReady, every service and IngressReady are True.
func TenantReady(in Inputs) metav1.Condition {
	var notReady []string
	reason := ""
	if in.Namespace.Status != metav1.ConditionTrue {
		notReady = append(notReady, in.Namespace.Type)
		reason = ReasonNamespaceNotReady
	}
	for _, s := range in.Services {
		if !s.Result.Ready {
			notReady = append(notReady, tlmv1alpha1.ServiceReadyConditionType(s.Blueprint))
			if reason == "" {
				reason = ReasonServicesNotReady
			}
		}
	}
	if in.Ingress.Status != metav1.ConditionTrue {
		notReady = append(notReady, in.Ingress.Type)
		if reason == "" {
			reason = ReasonIngressNotReady
		}
	}
	if reason == "" {
		return Condition(tlmv1alpha1.TenantConditionTenantReady, true, ReasonTenantReady,
			fmt.Sprintf("namespace, %d services and ingress are ready", len(in.Services)), in.Generation)
	}
	slices.Sort(notReady)
	return Condition(tlmv1alpha1.TenantConditionTenantReady, false, reason, "not ready: "+strings.Join(notReady, ", "), in.Generation)
}

// Services is status.services[], sorted by name.
func Services(in Inputs) []tlmv1alpha1.ServiceStatus {
	out := make([]tlmv1alpha1.ServiceStatus, 0, len(in.Services))
	for _, s := range in.Services {
		out = append(out, tlmv1alpha1.ServiceStatus{Name: s.Blueprint, ReadyReplicas: s.Result.ReadyReplicas, DesiredReplicas: s.Result.DesiredReplicas})
	}
	slices.SortFunc(out, func(a, b tlmv1alpha1.ServiceStatus) int { return strings.Compare(a.Name, b.Name) })
	return out
}

// Apply writes the observation into st. It removes the <Blueprint>ServiceReady conditions of
// blueprints that no longer apply and never touches AdminProvisioned or the onboarding fields.
func Apply(st *tlmv1alpha1.TenantStatus, in Inputs, url string) {
	prevPhase, prevGen := st.Phase, st.ObservedGeneration

	keep := map[string]bool{}
	for _, s := range in.Services {
		keep[tlmv1alpha1.ServiceReadyConditionType(s.Blueprint)] = true
	}
	st.Conditions = slices.DeleteFunc(st.Conditions, func(c metav1.Condition) bool {
		return strings.HasSuffix(c.Type, serviceReadySuffix) && !keep[c.Type]
	})

	meta.SetStatusCondition(&st.Conditions, in.Namespace)
	for _, s := range in.Services {
		meta.SetStatusCondition(&st.Conditions, ServiceCondition(s, in.Generation))
	}
	meta.SetStatusCondition(&st.Conditions, in.Ingress)
	meta.SetStatusCondition(&st.Conditions, TenantReady(in))

	st.Services = Services(in)
	if len(st.Services) == 0 {
		st.Services = nil
	}
	st.URL = url
	st.ObservedGeneration = in.Generation
	st.Phase = Phase(st.Conditions, prevPhase, prevGen, in.Generation, RolloutInProgress(in))
}

// ApplyDeleting writes the finalizer's view into st: NamespaceReady and TenantReady False, phase
// Deleting. reason is ReasonDeleting or ReasonDeletionBlocked. Every other condition, services[] and
// the URL stay as they were.
func ApplyDeleting(st *tlmv1alpha1.TenantStatus, namespace metav1.Condition, reason, message string, gen int64) {
	prevPhase, prevGen := st.Phase, st.ObservedGeneration
	meta.SetStatusCondition(&st.Conditions, namespace)
	meta.SetStatusCondition(&st.Conditions, Condition(tlmv1alpha1.TenantConditionTenantReady, false, reason, message, gen))
	st.ObservedGeneration = gen
	st.Phase = Phase(st.Conditions, prevPhase, prevGen, gen, false)
}
