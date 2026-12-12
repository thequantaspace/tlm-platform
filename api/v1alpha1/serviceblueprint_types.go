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
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
)

// DefaultEnablement says whether a service is on for a tenant that does not mention it.
// +kubebuilder:validation:Enum=optIn;optOut
type DefaultEnablement string

const (
	// DefaultEnablementOptIn means the service is off unless the tenant enables it.
	DefaultEnablementOptIn DefaultEnablement = "optIn"
	// DefaultEnablementOptOut means the service is on unless the tenant disables it.
	DefaultEnablementOptOut DefaultEnablement = "optOut"
)

// ParameterType is the value type of a blueprint parameter.
// +kubebuilder:validation:Enum=integer;string;boolean;number
type ParameterType string

const (
	ParameterTypeInteger ParameterType = "integer"
	ParameterTypeString  ParameterType = "string"
	ParameterTypeBoolean ParameterType = "boolean"
	ParameterTypeNumber  ParameterType = "number"
)

// IngressPathType is how an incoming path is matched. The values are the
// Gateway API HTTPRoute path match types.
// +kubebuilder:validation:Enum=Exact;PathPrefix;RegularExpression
type IngressPathType string

const (
	IngressPathTypeExact             IngressPathType = "Exact"
	IngressPathTypePathPrefix        IngressPathType = "PathPrefix"
	IngressPathTypeRegularExpression IngressPathType = "RegularExpression"
)

// ServiceBlueprintSpec defines how a service is deployed for a tenant.
type ServiceBlueprintSpec struct {
	// Target is the child custom resource created for each tenant.
	// +required
	Target BlueprintTarget `json:"target"`

	// DependsOn lists ServiceBlueprint names that must be Ready first.
	// +optional
	// +listType=set
	// +kubebuilder:validation:items:MinLength=1
	DependsOn []string `json:"dependsOn,omitempty"`

	// Eligibility says which tenants may use the service.
	// +required
	Eligibility Eligibility `json:"eligibility"`

	// DefaultEnablement says whether the service is on for tenants that do not mention it.
	// +required
	DefaultEnablement DefaultEnablement `json:"defaultEnablement"`

	// Parameters is the schema for the tenant's features.<name>.parameters, keyed by parameter name.
	// +optional
	Parameters map[string]ParameterSpec `json:"parameters,omitempty"`

	// ValueMapping maps a child CR value path to a source expression such as plan.replicas.
	// +optional
	ValueMapping map[string]string `json:"valueMapping,omitempty"`

	// Readiness says how to tell that the child CR is ready.
	// +required
	Readiness Readiness `json:"readiness"`

	// Ingress lists the HTTP paths this service serves on the tenant's host.
	// +optional
	// +listType=map
	// +listMapKey=path
	Ingress []IngressPath `json:"ingress,omitempty"`
}

// BlueprintTarget identifies the kind of child custom resource.
type BlueprintTarget struct {
	// APIVersion is the apiVersion of the child CR, for example example.com/v1.
	// +required
	// +kubebuilder:validation:MinLength=1
	APIVersion string `json:"apiVersion"`

	// Kind is the kind of the child CR.
	// +required
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=63
	// +kubebuilder:validation:Pattern=`^[A-Z][A-Za-z0-9]*$`
	Kind string `json:"kind"`
}

// Eligibility says which tenants may use a service.
type Eligibility struct {
	// Plans lists the plans that may use the service.
	// +required
	// +listType=set
	// +kubebuilder:validation:MinItems=1
	Plans []Plan `json:"plans"`

	// TenantSelector further restricts eligibility to tenants whose labels match.
	// +optional
	TenantSelector *metav1.LabelSelector `json:"tenantSelector,omitempty"`
}

// ParameterSpec describes one tenant-settable parameter.
type ParameterSpec struct {
	// Type is the value type of the parameter.
	// +required
	Type ParameterType `json:"type"`

	// Default is used when the tenant does not set the parameter.
	// +optional
	// +kubebuilder:pruning:PreserveUnknownFields
	Default *apiextensionsv1.JSON `json:"default,omitempty"`

	// Minimum is the smallest allowed value. It is a whole number and applies to every plan.
	// +optional
	Minimum *int64 `json:"minimum,omitempty"`

	// Maximum is the largest allowed value. It is a whole number and applies to every plan.
	// +optional
	Maximum *int64 `json:"maximum,omitempty"`
}

// Readiness says how to tell that a child CR is ready.
type Readiness struct {
	// Condition is the status condition type on the child CR that means Ready.
	// +required
	// +kubebuilder:validation:MinLength=1
	Condition string `json:"condition"`
}

// IngressPath is one HTTP path served on the tenant's host.
type IngressPath struct {
	// Path is the URL path. It must start with a slash.
	// +required
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:Pattern=`^/`
	Path string `json:"path"`

	// PathType is how the path is matched: Exact, PathPrefix or RegularExpression
	// (Gateway API HTTPRoute path match types).
	// +required
	PathType IngressPathType `json:"pathType"`

	// ServicePort is the port of the backend Service.
	// +required
	// +kubebuilder:validation:Minimum=1
	// +kubebuilder:validation:Maximum=65535
	ServicePort int32 `json:"servicePort"`
}

// +kubebuilder:object:root=true
// +kubebuilder:resource:scope=Cluster
// +kubebuilder:printcolumn:name="Kind",type=string,JSONPath=`.spec.target.kind`
// +kubebuilder:printcolumn:name="Default",type=string,JSONPath=`.spec.defaultEnablement`
// +kubebuilder:printcolumn:name="Age",type=date,JSONPath=`.metadata.creationTimestamp`

// ServiceBlueprint is the Schema for the serviceblueprints API.
type ServiceBlueprint struct {
	metav1.TypeMeta `json:",inline"`

	// metadata is a standard object metadata.
	// +optional
	metav1.ObjectMeta `json:"metadata,omitzero"`

	// spec defines the desired state of ServiceBlueprint.
	// +required
	Spec ServiceBlueprintSpec `json:"spec"`
}

// +kubebuilder:object:root=true

// ServiceBlueprintList contains a list of ServiceBlueprint.
type ServiceBlueprintList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitzero"`
	Items           []ServiceBlueprint `json:"items"`
}

func init() {
	SchemeBuilder.Register(func(s *runtime.Scheme) error {
		s.AddKnownTypes(SchemeGroupVersion, &ServiceBlueprint{}, &ServiceBlueprintList{})
		return nil
	})
}
