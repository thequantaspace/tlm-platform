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
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
)

// ExtendedNamespaceConditionReady is the condition type that reports readiness.
const ExtendedNamespaceConditionReady = "Ready"

// Reasons of the ExtendedNamespace Ready condition.
const (
	// ExtendedNamespaceReasonReady means the namespace and every prerequisite are ready.
	ExtendedNamespaceReasonReady = "Ready"
	// ExtendedNamespaceReasonNamespaceConflict means tenant-<tenantName> exists and another object controls it.
	ExtendedNamespaceReasonNamespaceConflict = "NamespaceConflict"
	// ExtendedNamespaceReasonApplyFailed means an apply or prune call failed.
	ExtendedNamespaceReasonApplyFailed = "ApplyFailed"
	// ExtendedNamespaceReasonNamespaceNotReady means the namespace is not Active.
	ExtendedNamespaceReasonNamespaceNotReady = "NamespaceNotReady"
	// ExtendedNamespaceReasonCertificatesNotReady means a service certificate is not Ready.
	ExtendedNamespaceReasonCertificatesNotReady = "CertificatesNotReady"
	// ExtendedNamespaceReasonReservedServiceName means spec.services lists a name TLM or every
	// tenant namespace already uses; the operator creates nothing for it.
	ExtendedNamespaceReasonReservedServiceName = "ReservedServiceName"
	// ExtendedNamespaceReasonTerminating means the ExtendedNamespace is being deleted; the message
	// says what the namespace's own deletion still waits for.
	ExtendedNamespaceReasonTerminating = "Terminating"
)

// ExtendedNamespaceSpec defines the desired state of an ExtendedNamespace.
// +kubebuilder:validation:XValidation:rule="!has(self.mailEgress) || self.mailEgress.all(s, has(self.services) && s in self.services)",message="every mailEgress item must be one of spec.services"
// +kubebuilder:validation:XValidation:rule="!has(self.operatorAccess) || self.operatorAccess.all(a, has(self.services) && a.service in self.services)",message="every operatorAccess service must be one of spec.services"
type ExtendedNamespaceSpec struct {
	// TenantName is the owning Tenant; the namespace is tenant-<tenantName>, so it is a
	// DNS label of at most 56 characters (63 minus the "tenant-" prefix).
	// It cannot change after creation.
	// +required
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=56
	// +kubebuilder:validation:XValidation:rule="self == oldSelf",message="tenantName is immutable"
	// +kubebuilder:validation:Pattern=`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`
	TenantName string `json:"tenantName"`

	// Plan is the plan of the owning tenant.
	// +required
	Plan Plan `json:"plan"`

	// Services are the names of the ServiceBlueprints that apply to the tenant. Each becomes a
	// ServiceAccount, Role, RoleBinding and Certificate name, so it is a DNS label.
	// +optional
	// +listType=set
	// +kubebuilder:validation:MaxItems=64
	// +kubebuilder:validation:items:MinLength=1
	// +kubebuilder:validation:items:MaxLength=63
	// +kubebuilder:validation:items:Pattern=`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`
	Services []string `json:"services,omitempty"`

	// MailEgress lists services, a subset of services, whose pods may reach the platform SMTP server.
	// +optional
	// +listType=set
	// +kubebuilder:validation:MaxItems=64
	// +kubebuilder:validation:items:MinLength=1
	// +kubebuilder:validation:items:MaxLength=63
	// +kubebuilder:validation:items:Pattern=`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`
	MailEgress []string `json:"mailEgress,omitempty"`

	// OperatorAccess lists, per service, the ports the tenant operator may reach for onboarding hooks.
	// +optional
	// +listType=map
	// +listMapKey=service
	// +kubebuilder:validation:MaxItems=64
	OperatorAccess []ServicePorts `json:"operatorAccess,omitempty"`
}

// ServicePorts is a set of ports on one service's pods.
type ServicePorts struct {
	// Service is one of spec.services.
	// +required
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=63
	// +kubebuilder:validation:Pattern=`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`
	Service string `json:"service"`

	// Ports are TCP ports.
	// +required
	// +listType=set
	// +kubebuilder:validation:MinItems=1
	// +kubebuilder:validation:MaxItems=8
	// +kubebuilder:validation:items:Minimum=1
	// +kubebuilder:validation:items:Maximum=65535
	Ports []int32 `json:"ports"`
}

// ExtendedNamespaceStatus defines the observed state of an ExtendedNamespace.
type ExtendedNamespaceStatus struct {
	// ObservedGeneration is the metadata.generation the status was last computed for.
	// +optional
	ObservedGeneration int64 `json:"observedGeneration,omitempty"`

	// Conditions report the detailed state of the namespace.
	// +optional
	// +listType=map
	// +listMapKey=type
	Conditions []metav1.Condition `json:"conditions,omitempty"`
}

// +kubebuilder:object:root=true
// +kubebuilder:subresource:status
// +kubebuilder:resource:scope=Cluster
// +kubebuilder:printcolumn:name="Tenant",type=string,JSONPath=`.spec.tenantName`
// +kubebuilder:printcolumn:name="Plan",type=string,JSONPath=`.spec.plan`
// +kubebuilder:printcolumn:name="Ready",type=string,JSONPath=`.status.conditions[?(@.type=="Ready")].status`
// +kubebuilder:printcolumn:name="Age",type=date,JSONPath=`.metadata.creationTimestamp`

// ExtendedNamespace is the Schema for the extendednamespaces API.
type ExtendedNamespace struct {
	metav1.TypeMeta `json:",inline"`

	// metadata is a standard object metadata.
	// +optional
	metav1.ObjectMeta `json:"metadata,omitzero"`

	// spec defines the desired state of ExtendedNamespace.
	// +required
	Spec ExtendedNamespaceSpec `json:"spec"`

	// status defines the observed state of ExtendedNamespace.
	// +optional
	Status ExtendedNamespaceStatus `json:"status,omitzero"`
}

// +kubebuilder:object:root=true

// ExtendedNamespaceList contains a list of ExtendedNamespace.
type ExtendedNamespaceList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitzero"`
	Items           []ExtendedNamespace `json:"items"`
}

func init() {
	SchemeBuilder.Register(func(s *runtime.Scheme) error {
		s.AddKnownTypes(SchemeGroupVersion, &ExtendedNamespace{}, &ExtendedNamespaceList{})
		return nil
	})
}
