#  Copyright Notice
#  Based on previous work by Luigi S. Teola, Mohsen S. Aldaadi, Muhammad Adnan, and Gregor Verbič (2025). All Rights Reserved
#  Based on previous work done in MATLAB and AMPL by Shariq Riaz, Archie C. Chapman, and Gregor Verbič (2017) . All Rights Reserved.

#  Notice
#  2025. Adrian Freiburg. Derived from the MAST and Sienna frameworks developed by the University of Sydney and NREL teams. This work is shared for research and educational use.
#  Attribution appreciated, warranty non-existent, caffeine essential.


using PowerSystems
using DataFrames
using XLSX
using ArgParse
using JSON


# Filter until end of dataset
function filter_data_end(df)
    for (i, row) in enumerate(eachrow(df))
        row_values = collect(row) 
        has_end_of_data = any(x -> x isa String && x == "END OF DATA", row_values)
        has_missing = any(ismissing, row_values)
        if has_end_of_data && has_missing
            return df[1:i-1, :]
        end
    end

    return df
end

function load_config(config_path::String)
    if isfile(config_path)
        return JSON.parsefile(config_path)
    else
        println("Warning: Config file '$config_path' not found. try again :)")
        return 0
    end
end

function parse_commandline()
    s = ArgParseSettings()
    @add_arg_table! s begin
        "--config"
            help = "Path to the configuration JSON file"
            default = joinpath(@__DIR__, "config.json")
        "--verbose"
            help = "Enable verbose logging"
            action = :store_true
        "--output"
            help = "Output CSV file path for decision variables"
            default = joinpath(@__DIR__, "decision_variables.csv")
    end
    return parse_args(s)
end

args = parse_commandline()
config = load_config(args["config"])
const ModelFile = config["model_file"]
const SYSTEM_BASE_MVA = config["system_base_mva"]


const DATA_DIR = joinpath(@__DIR__, "case_studies")
worksheet = joinpath(DATA_DIR, ModelFile)

Generator_data_df = filter_data_end(DataFrame(XLSX.readtable(worksheet, "Generator Data")))
Bus_data_df = filter_data_end(DataFrame(XLSX.readtable(worksheet, "Bus Data")))
Line_data_df = filter_data_end(DataFrame(XLSX.readtable(worksheet, "Branch Data")))
Storage_data_df = filter_data_end(DataFrame(XLSX.readtable(worksheet, "Utility Storage Data")))


# Creation of BUS objects

function bus_handling(Bus_data_df::DataFrame)

    bus_type_map = Dict(1 => ACBusTypes.PQ, 2 => ACBusTypes.PV, 3 => ACBusTypes.SLACK)

    bus_objects_by_name = Dict{String, Bus}()
    bus_number_counter = 0

    for i in 1:nrow(Bus_data_df)
        bus_name = Bus_data_df[i, "Bus Name"]

        if !haskey(bus_objects_by_name, bus_name)
            bus_number_counter += 1

            bus_type_num = Bus_data_df[i, "Bus Type"]
            min_voltage = Bus_data_df[i, "Minimum Voltage (pu)"]
            max_voltage = Bus_data_df[i, "Maximum Voltage (pu)"]
            base_kV = Bus_data_df[i, "Base_kV"]

            bus_ext_data = Dict{String, Any}()

            if hasproperty(Bus_data_df, Symbol("Wind Trace Name"))
                bus_ext_data["wind_trace_name"] = Bus_data_df[i, "Wind Trace Name"]
            else
                @debug "Column 'Wind Trace Name' not found for bus $(bus_name). Skipping."
            end

            # add pv trace name to ext if it has one 
            if hasproperty(Bus_data_df, Symbol("PV Trace Name"))
                bus_ext_data["pv_trace_name"] = Bus_data_df[i, "PV Trace Name"]
            else
                @debug "Column 'PV Trace Name' not found for bus $(bus_name). Skipping."
            end

            bus_obj = ACBus(;
                number = bus_number_counter,
                name = bus_name,
                bustype = bus_type_map[bus_type_num],
                angle = 0.0,
                magnitude = 1.0,
                voltage_limits = (min = min_voltage, max = max_voltage),
                base_voltage = base_kV,
                ext = bus_ext_data 
            )
            bus_objects_by_name[bus_name] = bus_obj
        end
    end
    bus_list = collect(values(bus_objects_by_name))


    # Creation of LOAD objects

    load_list = PowerLoad[]

    for i in 1:nrow(Bus_data_df)
        load_name = Bus_data_df[i, "Bus Name"] 
        bus_name_for_load = Bus_data_df[i, "Bus Name"] 

        demand_trace_name = Bus_data_df[i, "Demand Trace Name"]

        load_active_power_mw_actual = Bus_data_df[i, "Demand Trace Weightage"]
        power_factor = Bus_data_df[i, "Power Factor"]
        
        load_base_power_mva = 1.0 

        calculated_reactive_power_mvar = 0.0
        if power_factor == 0.0
            if load_active_power_mw_actual != 0.0
                @warn "Load '$load_name' has a power factor of 0 but non-zero active power. Reactive power is undefined/infinite. Setting to 0."
            end
        else
            calculated_reactive_power_mvar = load_active_power_mw_actual * tan(acos(power_factor))
        end

        max_active_power_mw = load_active_power_mw_actual
        max_reactive_power_mvar = calculated_reactive_power_mvar


        bus_for_load = get(bus_objects_by_name, bus_name_for_load, nothing)

        if isnothing(bus_for_load)
            @warn "Bus '$bus_name_for_load' for load '$load_name' not found. Skipping load creation."
            continue
        end

        load_ext_data = Dict{String, Any}(
            "demand_trace_name" => demand_trace_name, 
            "demand_trace_weightage" => load_active_power_mw_actual
        )

        load_obj = PowerLoad(;
            name = load_name,
            available = true,
            bus = bus_for_load,
            active_power = 0,# Per-unit
            reactive_power = 0, # Per-unit
            base_power = load_base_power_mva,
            max_active_power = 1, # Per-unit
            max_reactive_power = 0, # Per-unit
            ext = load_ext_data # ext for load traces
        )
        push!(load_list, load_obj)
    end

    return bus_list, load_list
end


function findbus(bus_list, bus_name)
    for bus in bus_list
        if bus.name == bus_name
            return bus
        end
    end
    error("Bus with name $bus_name not found.")
end



# Creation of line objects

function line_handling(Line_data_df)
    Line_data_dic = Dict()
    
    for i in 1:nrow(Line_data_df)
        line_dict = Dict(
            "End_1_Bus" => Line_data_df[!, "End 1 Bus Name"][i],
            "End_2_Bus" => Line_data_df[!, "End 2 Bus Name"][i],
            "In_Service" => Line_data_df[!, "In Service"][i],
            "Resistance_pu" => Line_data_df[!, "Resistance (pu)"][i],
            "Reactance_pu" => Line_data_df[!, "Reactance (pu)"][i],
            "Susceptance_pu" => Line_data_df[!, "Susceptance (pu)"][i],
            "Thermal_Limit_MVA" => Line_data_df[!, "Thermal Limit (MVA)"][i],
            "Nature_of_Line" => Line_data_df[!, "Nature of Line"][i],
            "Maximum_Angle_Limit_degree" => Line_data_df[!, "Maximum Angle Limit (degree)"][i]
        )
        
        Line_data_dic[Line_data_df[!, "Line Name"][i]] = line_dict
    end

    line_list = [
        Line(;
            name = line_name,
            available = line_data["In_Service"],
            active_power_flow = 0.0,
            reactive_power_flow = 0.0,
            arc = Arc(; 
            from = findbus(buses, line_data["End_1_Bus"]), 
            to = findbus(buses, line_data["End_2_Bus"])),
            r = ismissing(line_data["Resistance_pu"]) ? 0.0 : (isempty(line_data["Resistance_pu"]) ? 0.0 : line_data["Resistance_pu"]),
            x = ismissing(line_data["Reactance_pu"]) ? 0.0 : (isempty(line_data["Reactance_pu"]) ? 0.0 : line_data["Reactance_pu"]),
            b = (
                from = ismissing(line_data["Susceptance_pu"]) ? 0.0 : (isempty(line_data["Susceptance_pu"]) ? 0.0 : line_data["Susceptance_pu"]),
                to = ismissing(line_data["Susceptance_pu"]) ? 0.0 : (isempty(line_data["Susceptance_pu"]) ? 0.0 : line_data["Susceptance_pu"])
            ),
            
            rating = line_data["Thermal_Limit_MVA"] / SYSTEM_BASE_MVA,
            angle_limits = (-line_data["Maximum_Angle_Limit_degree"]* π / 180, line_data["Maximum_Angle_Limit_degree"]* π / 180)
        )
        for (line_name, line_data) in Line_data_dic
    ]
    return line_list
end


# Creation of GENERATOR objects 
function generator_handling(Generator_data_df)

    # Mapping generation types to Sienna PrimeMovers
    prime_mover_map = Dict(
        "BICT" => PrimeMovers.CC,
        "BlCT" => PrimeMovers.CC,
        "OCGT" => PrimeMovers.CT,
        "PV" => PrimeMovers.PVe,
        "WND" => PrimeMovers.WT
    )

    thermal_generators = []
    renewable_generators = []

    for row in eachrow(Generator_data_df)
        gen_name = row["Generator Name"]
        num_units = row["Number of Units"]

        if isnothing(num_units) || num_units < 1
            @warn "Skipping $(row["Generator Name"]) — Number of Units < 1"
            continue  
        end

        gen_data = row
        connected = (gen_data["Connected to Grid"] == 1)

        device_base_power_mva = gen_data["Apparent Power Rating (MVA)"]
        if device_base_power_mva <= 0
            @warn "Apparent Power Rating (MVA) for $(gen_name) is non-positive ($(device_base_power_mva)). Setting to 1.0."
            device_base_power_mva = 1.0
        end

        min_real_power_mw = gen_data["Minimum Real Power (MW)"]
        max_real_power_mw = gen_data["Maximum Real Power (MW)"]
        ramp_up_mw_min   = gen_data["Ramp Up Rate (MW/h)"]/60 # Sienna does ramp up rate per minute
        ramp_down_mw_min = gen_data["Ramp Down Rate (MW/h)"]/60

        min_active_power_pu = min_real_power_mw / device_base_power_mva
        max_active_power_pu = max_real_power_mw / device_base_power_mva
        active_power_limits_pu = (min = min_active_power_pu, max = max_active_power_pu)

        ramp_limits_pu = (
            up   = ramp_up_mw_min   / device_base_power_mva,
            down = ramp_down_mw_min / device_base_power_mva
        )


        gen_bus = findbus(buses, gen_data["Location Bus"])
        if isnothing(gen_bus)
            @warn "Bus '$(gen_data["Location Bus"])' not found for $(gen_name). Skipping."
            continue
        end

        fixed_cost = gen_data["Fix Cost (\$)"]
        startup_cost = gen_data["Start up Cost (\$)"]
        shutdown_cost = gen_data["Shut down Cost (\$)"]
        variable_cost = gen_data["Variable Cost (\$/MW)"]

        # Determine fuel type
        local_fuel_type = ThermalFuels.NATURAL_GAS
        if gen_data["Generation Tech"] == "BICT"
            local_fuel_type = ThermalFuels.COAL
        elseif gen_data["Generation Tech"] == "BlCT"
            local_fuel_type = ThermalFuels.COAL
        end

        # Create multiple units for each entry
        for unit_idx in 1:num_units
            unit_suffix = num_units > 1 ? "_$(unit_idx)" : ""
            unit_name = "$(gen_name)$(unit_suffix)"

            # THERMALS
            if gen_data["Generation Tech"] in ["BICT", "BlCT", "OCGT"]
                push!(thermal_generators, ThermalStandard(;
                    name = unit_name,
                    available = connected,
                    status = false,
                    bus = gen_bus,
                    active_power = 0.0,
                    reactive_power = 0.0,
                    rating = 1,
                    active_power_limits = active_power_limits_pu,
                    reactive_power_limits = nothing,
                    ramp_limits = ramp_limits_pu,
                    operation_cost = ThermalGenerationCost(;
                        variable = CostCurve(; value_curve = LinearCurve(variable_cost)),
                        fixed = fixed_cost,
                        start_up = startup_cost,
                        shut_down = shutdown_cost
                    ),
                    base_power = device_base_power_mva,
                    time_limits = (
                        up = gen_data["MUT (hour)"],
                        down = gen_data["MDT (hour)"]
                    ),
                    must_run = false,
                    prime_mover_type = prime_mover_map[gen_data["Generation Tech"]],
                    fuel = local_fuel_type
                ))

            # RENEWABLES
            else 
                gen_ext_data = Dict{String, Any}()
                if gen_data["Generation Tech"] == "PV"
                    gen_ext_data["trace_type"] = "pv"
                elseif gen_data["Generation Tech"] == "WND"
                    gen_ext_data["trace_type"] = "wind"
                else
                    @warn "Unknown renewable tech: $(gen_data["Generation Tech"]) for $(unit_name)."
                end

                push!(renewable_generators, RenewableDispatch(;
                    name = unit_name,
                    available = connected,
                    bus = gen_bus,
                    active_power = 0.0,
                    reactive_power = 0.0,
                    rating = 1,
                    prime_mover_type = prime_mover_map[gen_data["Generation Tech"]],
                    reactive_power_limits = (min = 0.0, max = 0.1),
                    power_factor = 1.0,
                    operation_cost = RenewableGenerationCost(; variable = CostCurve(; value_curve = LinearCurve(-variable_cost)), curtailment_cost = zero(CostCurve),),
                    base_power = device_base_power_mva,
                    ext = gen_ext_data
                ))
            end
        end
    end

    return thermal_generators, renewable_generators
end

# Creating storage objects 
function storage_handling(storage_data_df::DataFrame, buses::Vector{PowerSystems.Bus})
    storage_data_dic = Dict{String, Dict{String, Any}}()

    for i in 1:nrow(storage_data_df)

        is_connected_to_grid = (storage_data_df[!, "Connected to Grid"][i] == 1)

        storage_dict = Dict(
            "Location_Bus_Name" => storage_data_df[!, "Location Bus"][i],
            "Connected_to_Grid" => is_connected_to_grid,
            "Maximum_Storage_Capacity_MWh" => storage_data_df[!, "Maximum Storage Capacity (MWh)"][i],
            "Minimum_Storage_Capacity_MWh" => storage_data_df[!, "Minimum Storage Capacity (MWh)"][i],
            "Maximum_Charge_Rate_MW" => storage_data_df[!, "Maximum Charge Rate (MW/h)"][i],
            "Maximum_Discharge_Rate_MW" => storage_data_df[!, "Maximum Discharge Rate (MW/h)"][i],
            "Storage_Efficiency_Pct" => storage_data_df[!, "Storage Efficiency (%)"][i]
        )
        storage_data_dic[storage_data_df[!, "Utility Storage Name"][i]] = storage_dict
    end

    battery_list = PowerSystems.EnergyReservoirStorage[] 


    for (battery_name, battery_data) in storage_data_dic

        connected_bus = findbus(buses, battery_data["Location_Bus_Name"])
        if isnothing(connected_bus)
            @warn "Bus '$(battery_data["Location_Bus_Name"])' not found for battery '$(battery_name)'. Skipping this battery."
            continue
        end

        charge_eff = battery_data["Storage_Efficiency_Pct"] / 100.0
        discharge_eff = battery_data["Storage_Efficiency_Pct"] / 100.0
        
        max_power_mw_for_rating = max(battery_data["Maximum_Charge_Rate_MW"], battery_data["Maximum_Discharge_Rate_MW"])
        battery_rating_mva = max_power_mw_for_rating 

        min_energy_mwh = battery_data["Minimum_Storage_Capacity_MWh"]
        max_energy_mwh = battery_data["Maximum_Storage_Capacity_MWh"] 
        storage_level_min_ratio = min_energy_mwh / max_energy_mwh
        storage_level_max_ratio = 1.0 

        initial_level_ratio = min_energy_mwh / max_energy_mwh 

        push!(battery_list, EnergyReservoirStorage(;
            name = battery_name,
            available = battery_data["Connected_to_Grid"],
            bus = connected_bus, 
            prime_mover_type = PrimeMovers.BA, 
            storage_technology_type = StorageTech.LIB, 
            storage_capacity = max_energy_mwh, 
            storage_level_limits = (storage_level_min_ratio, storage_level_max_ratio), 
            
            initial_storage_capacity_level = initial_level_ratio, 
            rating = battery_rating_mva,
            active_power = 0.0,
            input_active_power_limits = (0.0, battery_data["Maximum_Charge_Rate_MW"]),
            output_active_power_limits = (0.0, battery_data["Maximum_Discharge_Rate_MW"]),
            efficiency = (in = charge_eff, out = discharge_eff), 
            reactive_power = 0.0, 
            reactive_power_limits = nothing, 
            base_power = 1,
            operation_cost = StorageCost(nothing), 
            conversion_factor = 1.0, 
            storage_target = 0.0, 
            services = Service[], 
            dynamic_injector = nothing, 
            ext = Dict{String, Any}(), 
        ))
    end

    return battery_list
end