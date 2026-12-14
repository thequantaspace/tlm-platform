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
	// +kubebuilder:validation:items:MaxLength=63
	// +kubebuilder:validation:items:Pattern=`^[a-z][a-z0-9]*(-[a-z][a-z0-9]*)*$`
	DependsOn []string `json:"dependsOn,omitempty"`

	// Eligibility says which tenants may use the service.
	// +required
	Eligibility Eligibility `json:"eligibility"`

	// DefaultEnablement says whether the service is on for tenants that do not mention it.
	// +required
	DefaultEnablement DefaultEnablement `json:"defaultEnablement"`

	// Parameters is the schema for the tenant's features.<name>.parameters, keyed by parameter name.
	// +optional
	// +kubebuilder:validation:XValidation:rule="self.all(k, k.size() <= 63 && k.matches('^[A-Za-z][A-Za-z0-9]*$'))",message="parameter names are letters and digits starting with a letter, so valueMapping can reference them"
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

	// Onboarding declares endpoints on this blueprint's Service that TLM calls to bootstrap the
	// tenant's first administrator. At most one applicable blueprint may declare each hook.
	// +optional
	Onboarding *Onboarding `json:"onboarding,omitempty"`

	// GeneratedSecrets are Secrets TLM creates in the tenant namespace, each with a random value,
	// before it creates this blueprint's child CR. TLM never overwrites them.
	// +optional
	// +listType=map
	// +listMapKey=name
	// +kubebuilder:validation:MaxItems=8
	GeneratedSecrets []GeneratedSecret `json:"generatedSecrets,omitempty"`

	// PlatformEgress lists the platform endpoints this blueprint's pods may reach. The pods must
	// carry the label tlm.quantaspace.com/service: <blueprint>.
	// +optional
	// +listType=set
	PlatformEgress []PlatformEndpoint `json:"platformEgress,omitempty"`
}

// Onboarding holds the hooks TLM calls to bootstrap a tenant's first administrator. The HTTP
// contract of each hook is TLM's onboarding contract, version 1.
// +kubebuilder:validation:MinProperties=1
type Onboarding struct {
	// ProvisionAdmin creates the administrator as a pending account and returns a setup token.
	// +optional
	ProvisionAdmin *ProvisionAdminHook `json:"provisionAdmin,omitempty"`

	// InviteAdmin sends the administrator the setup link.
	// +optional
	InviteAdmin *Hook `json:"inviteAdmin,omitempty"`

	// AdminStatus reports whether the administrator has finished setup.
	// +optional
	AdminStatus *Hook `json:"adminStatus,omitempty"`
}

// Hook is an HTTPS endpoint on the blueprint's own Service, reached with mutual TLS.
type Hook struct {
	// Path is the request path. It has no query or fragment.
	// +required
	// +kubebuilder:validation:MaxLength=256
	// +kubebuilder:validation:Pattern=`^/[^?#]*$`
	Path string `json:"path"`

	// ServicePort is the port of the blueprint's Service that serves the hook.
	// +required
	// +kubebuilder:validation:Minimum=1
	// +kubebuilder:validation:Maximum=65535
	ServicePort int32 `json:"servicePort"`
}

// ProvisionAdminHook is the provisionAdmin hook and how TLM builds the setup link.
type ProvisionAdminHook struct {
	Hook `json:",inline"`

	// SetupPath is the routed path of the page where the administrator sets a password. TLM builds
	// the setup link https://<host><setupPath>?token=<token> and smoke-checks GET <setupPath>. The
	// validating webhook requires it to be one of this blueprint's Exact ingress paths.
	// +required
	// +kubebuilder:validation:MaxLength=256
	// +kubebuilder:validation:Pattern=`^/[^?#]*$`
	SetupPath string `json:"setupPath"`

	// Fields are literal strings merged into the request body. TLM's own fields can't be overridden.
	// +optional
	// +kubebuilder:validation:MaxProperties=16
	// +kubebuilder:validation:XValidation:rule="!self.exists(k, k in ['firstName', 'lastName', 'email', 'reissueSetupToken'])",message="fields may not override TLM's request fields"
	Fields map[string]string `json:"fields,omitempty"`
}

// GeneratedSecret names a Secret and the data key that holds its random value.
type GeneratedSecret struct {
	// Name is the Secret name, a DNS label. Names starting with "tlm-" are reserved for TLM, and
	// names ending in "-tls" for the cert-manager Secret of each blueprint.
	// +required
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=253
	// +kubebuilder:validation:Pattern=`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`
	// +kubebuilder:validation:XValidation:rule="!self.startsWith('tlm-')",message="Secret names starting with tlm- are reserved"
	// +kubebuilder:validation:XValidation:rule="!self.endsWith('-tls')",message="Secret names ending in -tls are reserved for the blueprint's certificate Secrets"
	Name string `json:"name"`

	// Key is the data key that holds the value.
	// +required
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=253
	// +kubebuilder:validation:Pattern=`^[-._a-zA-Z0-9]+$`
	Key string `json:"key"`
}

// PlatformEndpoint is a platform service that tenant pods may reach.
// +kubebuilder:validation:Enum=mail
type PlatformEndpoint string

// PlatformEndpointMail is the platform SMTP server.
const PlatformEndpointMail PlatformEndpoint = "mail"

// BlueprintTarget identifies the kind of child custom resource.
type BlueprintTarget struct {
	// APIVersion is the apiVersion of the child CR, for example example.com/v1.
	// +required
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:Pattern=`^([a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*/)?v[0-9]+((alpha|beta)[0-9]+)?$`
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
// +kubebuilder:validation:XValidation:rule="!has(self.minimum) || !has(self.maximum) || self.minimum <= self.maximum",message="minimum must be less than or equal to maximum"
// +kubebuilder:validation:XValidation:rule="(!has(self.minimum) && !has(self.maximum)) || self.type in ['integer', 'number']",message="minimum and maximum apply only to integer and number parameters"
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
	// It has the shape of a metav1.Condition type.
	// +required
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=316
	// +kubebuilder:validation:Pattern=`^([a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*/)?(([A-Za-z0-9][-A-Za-z0-9_.]*)?[A-Za-z0-9])$`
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
// +kubebuilder:validation:XValidation:rule="self.metadata.name.size() <= 63 && self.metadata.name.matches('^[a-z][a-z0-9]*(-[a-z][a-z0-9]*)*$')",message="metadata.name must be lowercase segments joined by single '-', each starting with a letter, at most 63 characters (ADR 0001 decision 41)"
// +kubebuilder:validation:XValidation:rule="!self.metadata.name.startsWith('tlm-') && !(self.metadata.name in ['default', 'otel-collector'])",message="metadata.name is reserved: names starting with tlm-, default and otel-collector are already used by TLM and every tenant namespace"
// +kubebuilder:validation:XValidation:rule="!has(self.spec.dependsOn) || !(self.metadata.name in self.spec.dependsOn)",message="spec.dependsOn must not list the blueprint itself"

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
