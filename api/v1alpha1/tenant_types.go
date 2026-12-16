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
	"strings"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
)

// Fixed condition types reported on Tenant status. Each applicable blueprint
// adds its own condition, named by ServiceReadyConditionType.
const (
	TenantConditionNamespaceReady   = "NamespaceReady"
	TenantConditionIngressReady     = "IngressReady"
	TenantConditionAdminProvisioned = "AdminProvisioned"
	// TenantConditionTenantReady is True only when NamespaceReady, every
	// <Blueprint>ServiceReady and IngressReady are True. status.phase is Ready
	// exactly when it is True.
	TenantConditionTenantReady = "TenantReady"
)

// AnnotationResendInvite on a Tenant asks for a new setup token and invitation. Any value the
// operator hasn't acted on yet, as recorded in status.inviteResendHandled, triggers one resend.
const AnnotationResendInvite = "tlm.quantaspace.com/resend-invite"

// LabelService names the blueprint a pod belongs to. A blueprint that uses platformEgress or
// onboarding must put it on its pods, so TLM's NetworkPolicies can select them.
const LabelService = "tlm.quantaspace.com/service"

// TenantFinalizer is the tenant operator's finalizer. It keeps a deleted Tenant, in phase Deleting,
// until its ExtendedNamespace and the namespace tenant-<name> are gone.
const TenantFinalizer = "tlm.quantaspace.com/cleanup"

// ServiceReadyConditionType returns the Tenant condition type that reports
// whether one blueprint's service is ready. The blueprint name is split on
// '-' and '.', each segment gets an upper-case first letter, and
// "ServiceReady" is appended: "video-calls" becomes "VideoCallsServiceReady".
func ServiceReadyConditionType(blueprintName string) string {
	segments := strings.FieldsFunc(blueprintName, func(r rune) bool { return r == '-' || r == '.' })
	var b strings.Builder
	for _, seg := range segments {
		b.WriteString(strings.ToUpper(seg[:1]) + seg[1:])
	}
	b.WriteString("ServiceReady")
	return b.String()
}

// TenantPhase summarises where a tenant is in its lifecycle.
// +kubebuilder:validation:Enum=Pending;Provisioning;Ready;Degraded;Deleting
type TenantPhase string

const (
	TenantPhasePending      TenantPhase = "Pending"
	TenantPhaseProvisioning TenantPhase = "Provisioning"
	TenantPhaseReady        TenantPhase = "Ready"
	TenantPhaseDegraded     TenantPhase = "Degraded"
	TenantPhaseDeleting     TenantPhase = "Deleting"
)

// TenantSpec defines the desired state of a Tenant.
type TenantSpec struct {
	// DisplayName is the human-readable name of the tenant.
	// +required
	// +kubebuilder:validation:MinLength=1
	DisplayName string `json:"displayName"`

	// Subdomain is a DNS label; the tenant is served at <subdomain>.<rootDomain>.
	// The schema makes it immutable; the validating webhook checks that it is unique.
	// +required
	// +kubebuilder:validation:XValidation:rule="self == oldSelf",message="subdomain is immutable"
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=63
	// +kubebuilder:validation:Pattern=`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`
	Subdomain string `json:"subdomain"`

	// Plan is the tenant's commercial plan. It defaults to free.
	// +optional
	// +kubebuilder:default=free
	Plan Plan `json:"plan,omitempty"`

	// Features is keyed by platform feature or ServiceBlueprint name. Keys are checked
	// against registered blueprints by the validating webhook, not by the schema.
	// +optional
	Features map[string]FeatureSpec `json:"features,omitempty"`

	// Admin is the first administrator of the tenant.
	// +required
	Admin TenantAdmin `json:"admin"`
}

// FeatureSpec configures one feature of a tenant.
type FeatureSpec struct {
	// Enabled overrides the blueprint's defaultEnablement when set.
	// +optional
	Enabled *bool `json:"enabled,omitempty"`

	// Parameters is a free-form object passed to the child CR through valueMapping.
	// +optional
	// +kubebuilder:validation:Type=object
	// +kubebuilder:pruning:PreserveUnknownFields
	Parameters *apiextensionsv1.JSON `json:"parameters,omitempty"`
}

// TenantAdmin identifies the tenant's first administrator.
type TenantAdmin struct {
	// FirstName is the administrator's given name.
	// +required
	// +kubebuilder:validation:MinLength=1
	FirstName string `json:"firstName"`

	// LastName is the administrator's family name.
	// +required
	// +kubebuilder:validation:MinLength=1
	LastName string `json:"lastName"`

	// Email gets a coarse shape check here; full validation is the webhook's job.
	// +required
	// +kubebuilder:validation:MaxLength=254
	// +kubebuilder:validation:Pattern=`^[^@\s<>]+@[^@\s<>]+\.[^@\s<>]+$`
	Email string `json:"email"`
}

// TenantStatus defines the observed state of a Tenant.
type TenantStatus struct {
	// Phase summarises where the tenant is in its lifecycle.
	// +optional
	Phase TenantPhase `json:"phase,omitempty"`

	// URL is the address the tenant is served at.
	// +optional
	URL string `json:"url,omitempty"`

	// Services reports the replica readiness of each service deployed for the tenant.
	// +optional
	// +listType=map
	// +listMapKey=name
	Services []ServiceStatus `json:"services,omitempty"`

	// AdminProvisioned is true once the first administrator exists.
	// +optional
	AdminProvisioned bool `json:"adminProvisioned,omitempty"`

	// InvitationSent is true once the administrator invitation has been sent.
	// +optional
	InvitationSent bool `json:"invitationSent,omitempty"`

	// InvitationSentAt is when the app last accepted an invitation, the first one or a resend. It is
	// written with invitationSent and kept afterwards, also once the admin is active.
	// +optional
	InvitationSentAt *metav1.Time `json:"invitationSentAt,omitempty"`

	// AdminActivated is true once the administrator has accepted the invitation.
	// +optional
	AdminActivated bool `json:"adminActivated,omitempty"`

	// InviteResendHandled is the last value of the tlm.quantaspace.com/resend-invite annotation
	// that the operator acted on.
	// +optional
	// +kubebuilder:validation:MaxLength=253
	InviteResendHandled string `json:"inviteResendHandled,omitempty"`

	// ObservedGeneration is the metadata.generation the status was last computed for.
	// +optional
	ObservedGeneration int64 `json:"observedGeneration,omitempty"`

	// Conditions report the detailed state of the tenant.
	// +optional
	// +listType=map
	// +listMapKey=type
	Conditions []metav1.Condition `json:"conditions,omitempty"`
}

// ServiceStatus reports the replica readiness of one service.
type ServiceStatus struct {
	// Name is the ServiceBlueprint name.
	// +required
	// +kubebuilder:validation:MinLength=1
	Name string `json:"name"`

	// ReadyReplicas is the number of replicas that are ready.
	// +required
	// +kubebuilder:validation:Minimum=0
	ReadyReplicas int32 `json:"readyReplicas"`

	// DesiredReplicas is the number of replicas the service should have.
	// +required
	// +kubebuilder:validation:Minimum=0
	DesiredReplicas int32 `json:"desiredReplicas"`
}

// +kubebuilder:object:root=true
// +kubebuilder:subresource:status
// +kubebuilder:resource:scope=Cluster
// +kubebuilder:printcolumn:name="Subdomain",type=string,JSONPath=`.spec.subdomain`
// +kubebuilder:printcolumn:name="Plan",type=string,JSONPath=`.spec.plan`
// +kubebuilder:printcolumn:name="Phase",type=string,JSONPath=`.status.phase`
// +kubebuilder:printcolumn:name="URL",type=string,JSONPath=`.status.url`
// +kubebuilder:printcolumn:name="Age",type=date,JSONPath=`.metadata.creationTimestamp`
// +kubebuilder:validation:XValidation:rule="self.metadata.name.size() <= 56 && self.metadata.name.matches('^[a-z0-9]([-a-z0-9]*[a-z0-9])?$')",message="metadata.name must be a DNS label of at most 56 characters, so that tenant-<name> is a namespace name (ADR 0001 decision 10)"
// +kubebuilder:validation:XValidation:rule="!has(oldSelf.status) || !has(oldSelf.status.adminProvisioned) || !oldSelf.status.adminProvisioned || self.spec.admin == oldSelf.spec.admin",message="spec.admin can't change once status.adminProvisioned is true: the admin was provisioned from these values"

// Tenant is the Schema for the tenants API.
type Tenant struct {
	metav1.TypeMeta `json:",inline"`

	// metadata is a standard object metadata.
	// +optional
	metav1.ObjectMeta `json:"metadata,omitzero"`

	// spec defines the desired state of Tenant.
	// +required
	Spec TenantSpec `json:"spec"`

	// status defines the observed state of Tenant.
	// +optional
	Status TenantStatus `json:"status,omitzero"`
}

// +kubebuilder:object:root=true

// TenantList contains a list of Tenant.
type TenantList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitzero"`
	Items           []Tenant `json:"items"`
}

func init() {
	SchemeBuilder.Register(func(s *runtime.Scheme) error {
		s.AddKnownTypes(SchemeGroupVersion, &Tenant{}, &TenantList{})
		return nil
	})
}
